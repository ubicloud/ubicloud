# frozen_string_literal: true

require_relative "../model"
require_relative "../lib/net_ssh"

class Sshable < Sequel::Model
  prepend NetSsh::WarnUnsafe::Sshable

  one_to_one :rhizome_installation, key: :id, read_only: true

  # We need to unrestrict primary key so Sshable.new(...).save_changes works
  # in sshable_spec.rb.
  unrestrict_primary_key

  plugin ResourceMethods, redacted_columns: :host_keys, encrypted_columns: [:raw_private_key_1, :raw_private_key_2]

  SSH_CONNECTION_ERRORS = [
    Net::SSH::Disconnect,
    Net::SSH::ConnectionTimeout,
    Net::OpenTimeout,
    Errno::ECONNRESET,
    Errno::ECONNREFUSED,
    Errno::ETIMEDOUT,
    Errno::EHOSTUNREACH,
    SocketError,
    EOFError,
    IOError,
  ].freeze

  dataset_module do
    order :by_id, :id
    exclude :with_host_keys, host_keys: nil
  end

  def admin_label
    "#{unix_user}@#{host}"
  end

  class SshError < StandardError
    attr_reader :stdout, :stderr, :exit_code, :exit_signal

    def initialize(cmd, stdout, stderr, exit_code, exit_signal)
      @exit_code = exit_code
      @exit_signal = exit_signal
      @stdout = stdout
      @stderr = stderr
      super(message_prefix + cmd)
    end

    private

    def message_prefix
      "command exited with an error: "
    end
  end

  class SshTimeout < SshError
    private

    def message_prefix
      exit_signal ? "command killed by signal #{exit_signal}: " : "command timed out: "
    end
  end

  class SshOutputTooLarge < StandardError; end

  def keys
    [raw_private_key_1, raw_private_key_2].compact.map {
      SshKey.from_binary(it)
    }
  end

  def self.repl?
    REPL
  end

  def repl?
    self.class.repl?
  end

  MAX_TIMEOUT = Strand::LEASE_EXPIRATION - 39

  def write_file(path, content, user: nil, **)
    args = {path:, stdin: content, **}
    cmd_str = case user
    when nil
      "sudo tee :path > /dev/null"
    when :current
      "tee :path > /dev/null"
    else
      args[:user] = user
      "sudo -u :user tee :path > /dev/null"
    end

    cmd(cmd_str, **args)
  end

  def clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def cmd_json(cmd, **args)
    JSON.parse(cmd(cmd, **args))
  end

  def cmd(cmd, stdin: nil, log: true, timeout: MAX_TIMEOUT, session: nil, observe: true, max_output: nil)
    start = clock_time
    stdout = StringIO.new
    stderr = StringIO.new
    exit_code = nil
    exit_signal = nil
    channel_duration = nil

    if (apoptosis_at = Thread.current[:apoptosis_at])
      max_timeout = (apoptosis_at - start - 10).to_i.clamp(0, nil)
    end

    timeout = timeout&.clamp(0, max_timeout)
    if timeout == 0
      raise SshTimeout.new(cmd, "", "<did not execute due to timeout of 0>", 1, nil)
    end

    wait_deadline = if timeout
      start + timeout + 0.5
    end

    command_start = nil
    begin
      sess = session || connect
      command_start = clock_time
      ch = sess.open_channel do |ch|
        channel_duration = clock_time - start
        ch.exec(cmd) do |ch, success|
          ch.on_data do |ch, data|
            $stderr.write(data) if repl?
            stdout.write(data)
            check_output_size(stdout, stderr, max_output)
          end

          ch.on_extended_data do |ch, type, data|
            $stderr.write(data) if repl?
            stderr.write(data)
            check_output_size(stdout, stderr, max_output)
          end

          ch.on_request("exit-status") do |ch2, data|
            exit_code = data.read_long
          end

          ch.on_request("exit-signal") do |ch2, data|
            exit_signal = data.read_string
          end
          ch.send_data stdin
          ch.eof!
        end
      end
      channel_wait(ch, wait_deadline)
    rescue
      # A caller-supplied session is not in the thread-local cache and its
      # lifecycle is owned by the caller, so leave the cache alone.
      invalidate_cache_entry unless session
      observe_ssh_command("error", clock_time - command_start) if observe && command_start
      raise
    end

    stdout_str = stdout.string.freeze
    stderr_str = stderr.string.freeze
    success = exit_code&.zero?
    finish = clock_time
    duration = finish - start
    outcome = if success
      "success"
    elsif exit_code
      "failure"
    elsif exit_signal
      "signal"
    else
      "timeout"
    end
    observe_ssh_command(outcome, finish - command_start) if observe

    if log == true || (log == :on_error && !success)
      embed = {ubid:, timeout:, duration:,
               cmd:, exit_code:, exit_signal:}

      # Suppress large outputs to avoid annoyance in duplication
      # when in the REPL.  In principle, the user of the REPL could
      # read the Clog output and the feature of printing output in
      # real time to $stderr could be removed, but when supervising
      # a tty, I've found it can be useful to see data arrive in
      # real time from SSH.
      unless repl?
        embed[:stderr] = stderr_str
        embed[:stdout] = stdout_str
      end
      embed[:channel_duration] = channel_duration
      embed[:connect_duration] = @connect_duration if @connect_duration
      Clog.emit("ssh cmd execution", {ssh: embed})
    end

    fail (exit_code ? SshError : SshTimeout).new(cmd, stdout_str, stderr_str, exit_code, exit_signal) unless success

    stdout_str
  end

  def d_check(unit_name)
    cmd("common/bin/daemonizer2 check :unit_name", unit_name:)
  end

  def d_clean(unit_name)
    cmd("common/bin/daemonizer2 clean :unit_name", unit_name:)
  end

  def d_run(unit_name, *shelljoin_run_command, stdin: nil, log: true)
    cmd("common/bin/daemonizer2 run :unit_name :shelljoin_run_command", unit_name:, shelljoin_run_command:, stdin:, log:)
  end

  def d_restart(unit_name)
    cmd("common/bin/daemonizer2 restart :unit_name", unit_name:)
  end

  def d_stop(unit_name)
    cmd("common/bin/daemonizer2 stop :unit_name", unit_name:)
  end

  def d_logs(unit_name, lines: nil)
    if lines
      cmd("sudo journalctl -u :unit_name -n :lines --no-pager", unit_name:, lines:)
    else
      cmd("sudo journalctl -u :unit_name --no-pager", unit_name:)
    end
  end

  module NodelaySocket
    def self.open(host, port, options)
      socket = Socket.tcp(host, port, options[:bind_address], nil, connect_timeout: options[:timeout])
      socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      socket
    end
  end

  # A huge number of settings are needed to isolate net-ssh from the
  # host system and provide some anti-hanging assurance (keepalive,
  # timeout). The kex and encryption lists are in preference order;
  # rhizome/common/lib/sshd_config_setup.rb relies on it.
  COMMON_SSH_ARGS = {non_interactive: true, timeout: 10,
                     user_known_hosts_file: [], global_known_hosts_file: [],
                     verify_host_key: :accept_new, keys: [], key_data: [], use_agent: false,
                     keepalive: true, keepalive_interval: 3, keepalive_maxcount: 5,
                     kex: %w[mlkem768x25519-sha256 ecdh-sha2-nistp521 ecdh-sha2-nistp384 ecdh-sha2-nistp256 diffie-hellman-group-exchange-sha256 diffie-hellman-group14-sha256].freeze,
                     encryption: %w[aes256-ctr aes192-ctr aes128-ctr aes256-gcm@openssh.com aes128-gcm@openssh.com].freeze,
                     proxy: NodelaySocket}.freeze

  def maybe_ssh_session_lock_name
    SSH_SESSION_LOCK_NAME if defined?(SSH_SESSION_LOCK_NAME)
  end

  def connect
    Thread.current[:clover_ssh_cache] ||= {}

    # Cache hit, unless the session was closed underneath us, e.g. by
    # the server terminating the connection. Then reconnect.
    if (sess = Thread.current[:clover_ssh_cache][[host, unix_user]])
      return sess if live_session?(sess)
      invalidate_cache_entry
    end

    # Cache miss.
    start = clock_time
    begin
      sess = start_fresh_session
      @connect_duration = clock_time - start
      Thread.current[:clover_ssh_cache][[host, unix_user]] = sess

      if (lock_name = maybe_ssh_session_lock_name)
        lock_contents = <<LOCK
exec 999>/dev/shm/session-lock-:lock_name || exit 92
flock -xn 999 || { echo "Another session active: " :lock_name; exit 124; }
sleep infinity </dev/null >/dev/null 2>&1 &
disown
LOCK

        begin
          cmd(lock_contents, lock_name:, log: false, observe: false)
        rescue SshError
        end
      end
    rescue
      ControlPlaneMetrics.observe_ssh_connect(outcome: "error", duration: clock_time - start)
      raise
    end
    ControlPlaneMetrics.observe_ssh_connect(outcome: "success", duration: clock_time - start)

    sess
  end

  def live_session?(sess)
    return false if sess.closed?
    sess.process(0)
    !sess.closed?
  rescue IOError, *SSH_CONNECTION_ERRORS
    false
  end

  KnownHosts = Data.define(:host_keys, :new_host_keys) do
    def search_for(host, options = {})
      # net-ssh offers the known host key types first, in this order.
      keys = host_keys.partition { it.start_with?("ecdsa-sha2-nistp384 ") }.flatten.map do |str|
        _, blob = str.split(" ", 3)
        Net::SSH::HostKeyEntries::PubKey.new(Net::SSH::Buffer.new(blob.unpack1("m")).read_key)
      end

      Net::SSH::HostKeys.new(keys, host, self, options)
    end

    def add(host, key, options = {}.freeze)
      new_host_keys << "#{key.ssh_type} #{[key.to_blob].pack("m0")}"
    end
  end

  def start_fresh_session(timeout: COMMON_SSH_ARGS[:timeout], &block)
    new_host_keys = []
    args = {**COMMON_SSH_ARGS, timeout:, key_data: keys.map(&:private_key)}
    unless unix_user == "runneradmin"
      args[:known_hosts] = KnownHosts.new(host_keys || [], new_host_keys)
      args[:verify_host_key] = :always if host_keys
    end

    if block
      Net::SSH.start(host, unix_user, **args) do |session|
        log_weak_host_key(session)
        add_host_keys(new_host_keys)
        yield session
      end
    else
      sess = Net::SSH.start(host, unix_user, **args)
      log_weak_host_key(sess)
      add_host_keys(new_host_keys)
      sess
    end
  end

  def add_host_keys(keys)
    return if new?
    return if keys.empty?

    if this.where(host_keys:).update(host_keys: Sequel.pg_array((host_keys || []) + keys, :text)) == 1
      Clog.emit("sshable host keys added", {sshable_host_keys_added: {sshable: ubid, keys:}})
    end
    reload
  end

  def check_for_new_host_keys
    # If the Sshable doesn't have host keys, they will be added during
    # the first connection attempt, in which case this code isn't needed
    return unless host_keys

    start_fresh_session do |sess|
      handle_host_keys_update(sess)
      sess.send_global_request("keepalive@openssh.com") { nil }
      sess.loop { !sess.pending_requests.empty? }
    end
  rescue *SSH_CONNECTION_ERRORS, Net::SSH::Exception => ex
    Clog.emit("unable to check for new host keys", Util.exception_to_hash(ex, into: {sshable_check_for_new_host_keys_failure: {ubid:}}))
  end

  def invalidate_cache_entry
    Thread.current[:clover_ssh_cache]&.delete([host, unix_user])
  end

  def available?
    cmd("true") && true
  rescue *SSH_CONNECTION_ERRORS
    false
  end

  def self.reset_cache
    return [] unless (cache = Thread.current[:clover_ssh_cache])

    cache.filter_map do |key, sess|
      sess.close
      nil
    rescue => e
      e
    ensure
      cache.delete(key)
    end
  end

  private

  HOSTKEYS_PROVE_REQUEST = "hostkeys-prove-00@openssh.com"
  RSA_SIGNATURE_TYPES = %w[ssh-rsa rsa-sha2-256 rsa-sha2-512].freeze

  # Temporary, until weaker host keys are refused.
  def log_weak_host_key(sess)
    return unless host_keys&.any? { it.start_with?("ecdsa-sha2-nistp384 ") }

    key_type = sess.transport.algorithms.host_key
    Clog.emit("sshable weak host key", {sshable_weak_host_key: {ubid:, key_type:}}) unless key_type == "ecdsa-sha2-nistp384"
  end

  # For hosts with known host keys, check if they have additional host keys
  # using OpenSSH protocol extensions. If so, add those keys to host_keys.
  # This allows for newer, stronger keys to be automatically added and used.
  # This is not done automatically for every session for performance reasons.
  def handle_host_keys_update(sess)
    sess.on_global_request("hostkeys-00@openssh.com") do |data, _want_reply|
      matched = false
      new_keys = []

      until data.eof?
        blob = data.read_string
        begin
          key = Net::SSH::Buffer.new(blob).read_key
        rescue Net::SSH::UnsupportedKeyType
          # Unsupported key type
          next
        end

        str = "#{key.ssh_type} #{[blob].pack("m0")}"
        if host_keys.include?(str)
          matched = true
        else
          new_keys << [key, blob, str]
        end
      end

      if !matched
        Prog::PageNexus.assemble(
          "No matching existing host keys when checking for updated host keys",
          ["SshableHostKeyUpdate", id], ubid, resource_id: id, severity: "error",
        )
      elsif !new_keys.empty?
        args = new_keys.flat_map { |_, blob, _| [:string, blob] }
        sess.send_global_request(HOSTKEYS_PROVE_REQUEST, *args) do |success, response|
          next unless success

          session_id = sess.transport.algorithms.session_id
          proven_keys = new_keys.filter_map do |key, blob, str|
            next unless (sig_blob = response.read_string)

            sig_buffer = Net::SSH::Buffer.new(sig_blob)
            sig_type = sig_buffer.read_string
            next unless (key.ssh_type == "ssh-rsa") ? RSA_SIGNATURE_TYPES.include?(sig_type) : (sig_type == key.ssh_type)

            signed_data = Net::SSH::Buffer.from(:string, HOSTKEYS_PROVE_REQUEST, :string, session_id, :string, blob).to_s
            begin
              str if key.ssh_do_verify(sig_buffer.read_string, signed_data, host_key: sig_type)
            rescue
              false
            end
          end

          add_host_keys(proven_keys) unless proven_keys.empty?
        end
      end

      false
    end
  end

  def check_output_size(stdout, stderr, max_output)
    if max_output && stdout.size + stderr.size > max_output
      fail SshOutputTooLarge, "command output is larger than #{max_output} bytes"
    end
  end

  def observe_ssh_command(outcome, duration)
    prog, label = Thread.current[:strand_run]
    ControlPlaneMetrics.observe_ssh_command(prog: prog || "", label: label || "", outcome:, duration:)
  end

  def channel_wait(ch, wait_deadline)
    if wait_deadline
      ch.connection.loop do
        ch.active? && clock_time < wait_deadline
      end
      ch.close
    else
      ch.wait
    end
  end
end

# Table: sshable
# Columns:
#  id                | uuid   | PRIMARY KEY
#  host              | text   |
#  raw_private_key_1 | text   |
#  raw_private_key_2 | text   |
#  unix_user         | text   | NOT NULL DEFAULT 'rhizome'::text
#  host_keys         | text[] |
# Indexes:
#  sshable_pkey     | PRIMARY KEY btree (id)
#  sshable_host_key | UNIQUE btree (host)
# Referenced By:
#  rhizome_installation | rhizome_installation_id_fkey | (id) REFERENCES sshable(id) ON DELETE CASCADE
#  vm_host              | vm_host_id_fkey              | (id) REFERENCES sshable(id)

# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "ember_config"
require_relative "transient_unit"
require "fileutils"
require "json"
require "socket"

class EmberVm
  attr_reader :slot

  # Files the slot user could have put in root's way are opened without
  # following a link, or waiting on a FIFO.
  SAFE_READ = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
  SERIAL_READ_LIMIT = 16 * 1024 * 1024
  API_TIMEOUT = 30
  API_RESPONSE_LIMIT = 1024 * 1024

  def initialize(slot, ch_version:)
    @slot = slot
    @ch_version = ch_version
  end

  def api_sock = File.join(@slot.dir, "ch-api.sock")

  def serial_log = File.join(@slot.dir, "serial.log")

  def unit = "#{@slot.name}.service"

  def ch_bin = "/opt/cloud-hypervisor/v#{@ch_version}/cloud-hypervisor"

  def boot(root_image:, memory_mib:, vcpus:)
    clean_paths
    FileUtils.rm_f(serial_log)
    TransientUnit.start(unit, unit_text("Ember template build #{@slot.name}", [
      "--api-socket path=#{api_sock}",
      "--kernel /opt/fw/CLOUDHV-202311.fd",
      "--disk path=#{root_image},readonly=on,id=root",
      "--console off --serial file=#{serial_log}",
      "--cpus boot=#{vcpus}",
      "--memory size=#{memory_mib}M,shared=on",
      # One queue pair, as the slot's TAP has a single queue.
      "--net mac=#{EmberConfig::GUEST_MAC},tap=cltap,ip=,mask=,num_queues=2",
      "--balloon size=0,free_page_reporting=on",
      "--rng src=/dev/urandom",
    ].join(" ")))
    wait_api(timeout: 120)
  end

  def unit_text(description, args)
    <<~UNIT
      [Unit]
      Description=#{description}
      After=network.target

      [Service]
      Slice=ember.slice
      NetworkNamespacePath=/var/run/netns/#{@slot.netns}
      User=#{@slot.name}
      Group=#{@slot.name}
      AmbientCapabilities=CAP_NET_ADMIN
      CapabilityBoundingSet=CAP_NET_ADMIN
      ExecStartPre=/usr/bin/rm -f #{api_sock}
      ExecStart=#{ch_bin} -v #{args}
      Restart=no
    UNIT
  end

  def clean_paths
    [api_sock, "#{api_sock}.lock"].each { |path| FileUtils.rm_f(path) }
    FileUtils.mkdir_p(@slot.dir)
  end

  def pause_vm
    api_put("/api/v1/vm.pause")
  end

  # Reads what is new since the last look, with enough overlap to catch a
  # marker split across two reads.
  def wait_serial(marker, timeout:)
    deadline = monotonic + timeout
    offset = 0
    loop do
      output = serial_output(offset)
      return true if output&.include?(marker)
      offset += [output.bytesize - marker.bytesize, 0].max if output
      raise "#{@slot.name} never printed #{marker}" if monotonic > deadline
      sleep 0.1
    end
  end

  def snapshot_dir = File.join(@slot.dir, "snapshot")

  # The VMM writes the snapshot as the slot user, so the slot user makes the
  # directory for it, and root follows no path the slot user could have
  # swapped for a link.
  def snapshot
    as_slot_user("rm", "-rf", snapshot_dir)
    as_slot_user("mkdir", snapshot_dir)
    api_put("/api/v1/vm.snapshot", {"destination_url" => "file://#{snapshot_dir}"})
  end

  # Copies the snapshot out of the slot into a directory root owns, where
  # every slot can read it and none can change it. Only the snapshot
  # directory itself and the files directly in it are opened, each without
  # following a link.
  def save_snapshot(destination_dir)
    FileUtils.mkdir_p(destination_dir)
    File.open(snapshot_dir, SAFE_READ) do |dir|
      fail "#{snapshot_dir} is not a directory" unless dir.stat.directory?
      source = "/proc/self/fd/#{dir.fileno}"
      Dir.children(source).each do |name|
        File.open(File.join(source, name), SAFE_READ) do |file|
          fail "#{name} in the snapshot is not a regular file" unless file.stat.file?
          File.open(File.join(destination_dir, name), File::WRONLY | File::CREAT | File::EXCL, 0o644) { |copy| IO.copy_stream(file, copy) }
        end
      end
    end
    as_slot_user("rm", "-rf", snapshot_dir)
  end

  def shutdown
    begin
      api_put("/api/v1/vmm.shutdown")
    rescue SystemCallError, RuntimeError
      nil
    end
    deadline = monotonic + 10
    sleep 0.01 while running? && monotonic < deadline
    r("systemctl", "stop", unit)
  rescue CommandFail
    nil
  end

  def running?
    r("systemctl", "is-active", "--quiet", unit)
    true
  rescue CommandFail
    false
  end

  def wait_api(timeout: 30)
    deadline = monotonic + timeout
    loop do
      code, = api_get("/api/v1/vmm.ping")
      return true if code == 200
      raise "cloud-hypervisor never answered for #{@slot.name}" if monotonic > deadline
      sleep 0.0005
    end
  end

  private

  def serial_output(offset)
    File.open(serial_log, SAFE_READ) do |file|
      fail "#{serial_log} is not a regular file" unless file.stat.file?
      file.pread(SERIAL_READ_LIMIT, offset)
    rescue EOFError
      ""
    end
  rescue Errno::ENOENT
    nil
  end

  def as_slot_user(*command)
    r("runuser", "-u", @slot.name, "--", *command)
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def api_get(path)
    socket = UNIXSocket.new(api_sock)
    socket.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n")
    read_http(socket)
  rescue SystemCallError
    [nil, nil]
  end

  def api_put(path, body = nil)
    headers = "PUT #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n"
    payload = +""
    if body
      payload << JSON.generate(body)
      headers << "Content-Type: application/json\r\nContent-Length: #{payload.bytesize}\r\n"
    end
    socket = UNIXSocket.new(api_sock)
    socket.write("#{headers}\r\n#{payload}")
    code, response = read_http(socket)
    raise "cloud-hypervisor #{path} returned #{code}: #{response}" unless (200..299).cover?(code.to_i)
    response
  end

  # A response that does not complete within the deadline and size limit
  # has no status.
  def read_http(socket)
    raw = +""
    deadline = monotonic + API_TIMEOUT
    complete = loop do
      remaining = deadline - monotonic
      break false unless remaining > 0 && IO.select([socket], nil, nil, remaining)
      chunk = socket.read_nonblock(65_536, exception: false)
      break false if chunk.nil?
      next if chunk == :wait_readable
      raw << chunk
      break false if raw.bytesize > API_RESPONSE_LIMIT
      break true if raw.include?("\r\n\r\n") && complete_body?(raw)
    end
    socket.close
    return [nil, nil] unless complete
    head, _, body = raw.partition("\r\n\r\n")
    [head.lines.first.to_s.split[1].to_i, body]
  end

  def complete_body?(raw)
    head, _, body = raw.partition("\r\n\r\n")
    length = head[/Content-Length: (\d+)/i, 1]
    length.nil? || body.bytesize >= length.to_i
  end
end

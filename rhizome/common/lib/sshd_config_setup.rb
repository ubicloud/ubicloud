# frozen_string_literal: true

require_relative "util"

class SshdConfigSetup
  CONFIG_PATH = "/etc/ssh/sshd_config.d/10-clover.conf"

  # sshd refuses to start on a kex name it does not know. The @openssh.com
  # sntrup name is post-quantum and every fleet OpenSSH (8.9+) knows it. ML-KEM
  # needs 9.9+, so it is added only where ssh -Q kex lists it. The control-plane
  # net-ssh speaks only the ecdh-sha2-nistp* and diffie-hellman names.
  KEX_ALGORITHMS = %w[
    sntrup761x25519-sha512@openssh.com
    curve25519-sha256@libssh.org
    ecdh-sha2-nistp521
    ecdh-sha2-nistp384
    ecdh-sha2-nistp256
    diffie-hellman-group-exchange-sha256
  ].freeze

  MLKEM = "mlkem768x25519-sha256"

  # Taken from https://infosec.mozilla.org/guidelines/openssh
  def config
    <<~CONFIG
      # Supported HostKey algorithms by order of preference.
      HostKey /etc/ssh/ssh_host_ed25519_key
      HostKey /etc/ssh/ssh_host_rsa_key
      HostKey /etc/ssh/ssh_host_ecdsa_key

      KexAlgorithms #{kex_algorithms.join(",")}

      Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr

      MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-512,hmac-sha2-256,umac-128@openssh.com

      # Password based logins are disabled - only public key based logins are allowed.
      AuthenticationMethods publickey

      # LogLevel VERBOSE logs user's key fingerprint on login. Needed to have a clear audit track of which key was using to log in.
      LogLevel VERBOSE

      # Terminate sessions with clients that cannot return packets rapidly.
      ClientAliveInterval 2
      ClientAliveCountMax 20

      # Increase the maximum number of concurrent unauthenticated connections.
      MaxStartups 50:1:150

      # Reduce the time allowed for login.
      LoginGraceTime 20s
    CONFIG
  end

  def kex_algorithms
    r("ssh", "-Q", "kex").split("\n").include?(MLKEM) ? [MLKEM, *KEX_ALGORITHMS] : KEX_ALGORITHMS
  end

  def run
    content = config
    previous = File.read(CONFIG_PATH) if File.exist?(CONFIG_PATH)
    safe_write_to_file(CONFIG_PATH, perm: 0o644) do |f|
      f.write(content)
      fsync_or_fail(f)
      r "/usr/sbin/sshd", "-t", "-f", f.path
    end
    begin
      r "/usr/sbin/sshd", "-t"
    rescue CommandFail
      if previous
        safe_write_to_file(CONFIG_PATH, previous, perm: 0o644)
      else
        File.delete(CONFIG_PATH)
      end
      raise
    end
    r "systemctl", "reload", "ssh"
  end
end

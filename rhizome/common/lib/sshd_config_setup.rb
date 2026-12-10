# frozen_string_literal: true

require "openssl"
require_relative "util"

class SshdConfigSetup
  CONFIG_PATH = "/etc/ssh/sshd_config.d/10-clover.conf"

  # sshd refuses to start on a name it does not know. Only three clients
  # connect: operators' OpenSSH, which gets sntrup761 (the @openssh.com name,
  # known to every fleet OpenSSH since 8.9) or ML-KEM where ssh -Q kex lists
  # it, net-ssh on the control plane, which gets ecdh-sha2-nistp521,
  # aes256-ctr and hmac-sha2-512-etm@openssh.com, and the Kubernetes CSI's
  # node-to-node rsync, which pins aes128-gcm@openssh.com. Nothing else is
  # offered.
  KEX_ALGORITHMS = %w[
    sntrup761x25519-sha512@openssh.com
    ecdh-sha2-nistp521
  ].freeze

  MLKEM = "mlkem768x25519-sha256"

  P384_HOST_KEY = "/etc/ssh/ssh_host_ecdsa384_key"

  def config
    <<~CONFIG
      # Host keys sshd offers. Each client picks one by its own preference.
      HostKey /etc/ssh/ssh_host_ed25519_key
      HostKey /etc/ssh/ssh_host_ecdsa384_key
      HostKey /etc/ssh/ssh_host_rsa_key
      HostKey /etc/ssh/ssh_host_ecdsa_key

      KexAlgorithms #{kex_algorithms.join(",")}

      Ciphers chacha20-poly1305@openssh.com,aes256-ctr,aes128-gcm@openssh.com

      MACs hmac-sha2-512-etm@openssh.com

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
    unless File.exist?(P384_HOST_KEY)
      safe_write_to_file(P384_HOST_KEY, perm: 0o600) do |f|
        f.write(OpenSSL::PKey::EC.generate("secp384r1").to_pem)
        fsync_or_fail(f)
      end
      sync_parent_dir(P384_HOST_KEY)
    end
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

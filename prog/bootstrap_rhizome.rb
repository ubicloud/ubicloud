# frozen_string_literal: true

require_relative "../lib/util"

class Prog::BootstrapRhizome < Prog::Base
  subject_is :sshable
  semaphore :destroy

  frame_reader :target_folder, :no_bundler_install

  def user
    @user ||= frame.fetch("user", "root")
  end

  label def start
    sshable.update(raw_private_key_1: SshKey.generate.keypair) if sshable.raw_private_key_1.nil?
    hop_setup
  end

  # Taken from https://infosec.mozilla.org/guidelines/openssh
  SSHD_CONFIG = <<SSHD_CONFIG
# Supported HostKey algorithms by order of preference.
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key
HostKey /etc/ssh/ssh_host_ecdsa_key

KexAlgorithms curve25519-sha256@libssh.org,ecdh-sha2-nistp521,ecdh-sha2-nistp384,ecdh-sha2-nistp256,diffie-hellman-group-exchange-sha256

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
SSHD_CONFIG

  LOGIND_CONFIG = <<LOGIND
[Login]
KillOnlyUsers=rhizome
KillUserProcesses=yes
LOGIND

  label def setup
    pop "rhizome user bootstrapped and source installed" if retval&.dig("msg") == "installed rhizome"

    key_data = sshable.keys.map(&:private_key)
    no_bundler_install = (self.no_bundler_install == true).to_s
    Util.rootish_ssh(sshable.host, user, key_data, <<SH, LOGIND_CONFIG:, SSHD_CONFIG:, public_keys: sshable.keys.map(&:public_key).join("\n"), no_bundler_install:)
set -ueo pipefail
if [ :no_bundler_install = false ] || ! command -v git >/dev/null; then
  sudo apt-get update
fi
if [ :no_bundler_install = false ]; then
  sudo apt-get -y install ruby-bundler
fi
command -v git >/dev/null || sudo apt-get -y install git netcat-openbsd
sudo which bundle
if id rhizome &>/dev/null; then
  procs=$(ps -u rhizome -o pid,comm,args --no-headers) || [ $? -eq 1 ]
  if [ -n "$procs" ]; then
    echo "Terminating rhizome processes:"
    echo "$procs"
    sudo pkill -u rhizome || [ $? -eq 1 ]
    sleep 1
  fi
  sudo userdel -r rhizome
fi
sudo adduser --disabled-password --gecos '' rhizome
echo 'rhizome ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/98-rhizome
sudo install -d -o rhizome -g rhizome -m 0700 /home/rhizome/.ssh
sudo install -o rhizome -g rhizome -m 0600 /dev/null /home/rhizome/.ssh/authorized_keys
sudo mkdir -p /etc/systemd/logind.conf.d
echo :LOGIND_CONFIG | sudo tee /etc/systemd/logind.conf.d/rhizome.conf > /dev/null
echo :SSHD_CONFIG | sudo tee /etc/ssh/sshd_config.d/10-clover.conf > /dev/null
if [ -f /etc/pam.d/sshd ] && ! grep -q 'pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd; then
  sudo sed -i -E '/^session[[:blank:]]+optional[[:blank:]]+pam_motd[.]so/i session [success=1 default=ignore] pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd
fi
echo :public_keys | sudo tee /home/rhizome/.ssh/authorized_keys > /dev/null
sync
SH

    push Prog::InstallRhizome, {"target_folder" => target_folder}
  end
end

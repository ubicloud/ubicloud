# frozen_string_literal: true

require_relative "../lib/util"

class Prog::BootstrapRhizome < Prog::Base
  subject_is :sshable
  semaphore :destroy

  frame_reader :target_folder, :no_bundler_install

  def transaction_around_run?
    false
  end

  def user
    @user ||= frame.fetch("user", "root")
  end

  def clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def seconds_until_apoptosis
    if (apoptosis_at = Thread.current[:apoptosis_at])
      (apoptosis_at - clock_time).to_i
    else
      Sshable::MAX_TIMEOUT
    end
  end

  label def start
    # No transaction needed. If the UPDATE succeeds and it doesn't hop, it skips the UPDATE on next run.
    if sshable.raw_private_key_1.nil?
      allow_database_modifications!
      sshable.raw_private_key_1 = SshKey.generate.keypair
      sshable.save_changes(transaction: false)
    end
    hop_setup
  end

  LOGIND_CONFIG = <<LOGIND
[Login]
KillOnlyUsers=rhizome
KillUserProcesses=yes
LOGIND

  label def setup
    keys = sshable.keys
    key_data = keys.map(&:private_key)
    public_keys = keys.map(&:public_key).join("\n")
    no_bundler_install = (self.no_bundler_install == true).to_s
    step_deadline = seconds_until_apoptosis - 10
    Util.rootish_ssh(sshable.host, user, key_data, <<SH, LOGIND_CONFIG:, public_keys:, no_bundler_install:, step_deadline:)
set -ueo pipefail
step_deadline=:step_deadline
# Run an apt-get step with a timeout, unless a previous attempt already completed it.
run_apt_get_step() {
  local step=$1
  shift
  if [ -e .completed-$step ]; then
    return 0
  fi
  local remaining=$((step_deadline - SECONDS))
  if [ $remaining -le 0 ]; then
    echo "Not enough time remaining before apoptosis to run step: $step" >&2
    exit 1
  fi
  timeout $remaining sudo apt-get "$@" || exit
  touch .completed-$step
}
if [ :no_bundler_install = false ] || ! command -v git >/dev/null; then
  run_apt_get_step apt-get-update update
fi
if [ :no_bundler_install = false ]; then
  run_apt_get_step apt-get-install-ruby-bundler -y install ruby-bundler
fi
command -v git >/dev/null || run_apt_get_step apt-get-install-git -y install git netcat-openbsd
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
if [ -f /etc/pam.d/sshd ] && ! grep -q 'pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd; then
  sudo sed -i -E '/^session[[:blank:]]+optional[[:blank:]]+pam_motd[.]so/i session [success=1 default=ignore] pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd
fi
echo :public_keys | sudo tee /home/rhizome/.ssh/authorized_keys > /dev/null
sync
rm -f .completed-*
SH

    hop_push :configure_sshd, Prog::InstallRhizome, new_frame: {"target_folder" => target_folder}
  end

  label def configure_sshd
    hop_push :finish, Prog::SetupSshdConfig
  end

  label def finish
    pop "rhizome user bootstrapped and source installed"
  end
end

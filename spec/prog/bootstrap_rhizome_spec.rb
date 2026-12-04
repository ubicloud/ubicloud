# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::BootstrapRhizome do
  subject(:br) { described_class.new(st) }

  let(:ssh_key) { SshKey.new(Ed25519::SigningKey.new("\x00" * 32)) }
  let(:sshable) {
    Sshable.create(
      host: "192.168.1.100",
      raw_private_key_1: ssh_key.keypair,
    )
  }
  let(:st) {
    Strand.create_with_id(sshable, prog: "BootstrapRhizome", stack: [{"target_folder" => "host"}], label: "start")
  }

  describe "#start" do
    it "generates a keypair" do
      sshable.update(raw_private_key_1: nil)
      expect { br.start }.to hop("setup", "BootstrapRhizome")
      expect(sshable.reload.raw_private_key_1).to be_instance_of(String)
      expect(sshable.raw_private_key_1.length).to eq(64)
    end

    it "does not generate a keypair if there is already one" do
      original_key = sshable.raw_private_key_1
      expect { br.start }.to hop("setup", "BootstrapRhizome")
      expect(sshable.reload.raw_private_key_1).to eq(original_key)
    end
  end

  describe "#setup" do
    before { st.update(label: "setup") }

    it "runs initializing shell with public keys" do
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).and_yield(session)
      expect(session).to receive(:_exec!).with(<<'FIXTURE').and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
set -ueo pipefail
if [ false = false ] || ! command -v git >/dev/null; then
  sudo apt-get update
fi
if [ false = false ]; then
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
echo \[Login\]'
'KillOnlyUsers\=rhizome'
'KillUserProcesses\=yes'
' | sudo tee /etc/systemd/logind.conf.d/rhizome.conf > /dev/null
if [ -f /etc/pam.d/sshd ] && ! grep -q 'pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd; then
  sudo sed -i -E '/^session[[:blank:]]+optional[[:blank:]]+pam_motd[.]so/i session [success=1 default=ignore] pam_succeed_if.so quiet user = rhizome' /etc/pam.d/sshd
fi
echo ssh-ed25519\ AAAAC3NzaC1lZDI1NTE5AAAAIDtqJ7zOtqQtYqOo0CpvDXNlMhV3HeJDpjrASKGLWdop | sudo tee /home/rhizome/.ssh/authorized_keys > /dev/null
sync
FIXTURE

      expect { br.setup }.to hop("start", "InstallRhizome") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("target_folder" => "host", "link" => ["BootstrapRhizome", "configure_sshd"])
      }
    end
  end

  describe "#configure_sshd" do
    it "pushes SetupSshdConfig, returning to finish" do
      expect { br.configure_sshd }.to hop("start", "SetupSshdConfig") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("link" => ["BootstrapRhizome", "finish"])
      }
    end
  end

  describe "#finish" do
    it "pops" do
      expect { br.finish }.to exit({"msg" => "rhizome user bootstrapped and source installed"})
    end
  end
end

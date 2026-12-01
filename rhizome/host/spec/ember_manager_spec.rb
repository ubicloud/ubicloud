# frozen_string_literal: true

require_relative "../lib/ember_manager"

RSpec.describe EmberManager do
  subject(:manager) {
    described_class.new(max_slots: 3, ip6_block: "2a01:4f8:120:9208:2::/79", ch_version: "53.0")
  }

  def expect_userfaultfd(gid:, mode:)
    expect(File).to receive(:stat).with("/dev/userfaultfd").and_return(instance_double(File::Stat, gid: gid, mode: mode))
    allow(Etc).to receive(:getgrnam).with("ember").and_return(Etc::Group.new("ember", "x", 990))
  end

  def expect_host_prepared
    expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(true)
    expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/ch-remote").and_return(true)
    expect(File).to receive(:exist?).with("/dev/userfaultfd").and_return(true)
    expect(FileUtils).to receive(:mkdir_p).with([EmberConfig::VM_ROOT, EmberConfig::STATE_DIR])
    lock = instance_double(File)
    expect(File).to receive(:open).with("/var/lib/ember/setup.lock", File::RDWR | File::CREAT).and_yield(lock)
    expect(lock).to receive(:flock).with(File::LOCK_EX)
    expect(manager).to receive(:r).with("sysctl", "-q", "-w", "net.ipv6.conf.all.forwarding=1")
    expect(manager).to receive(:r).with("groupadd", "--force", "--system", "ember")
    expect(manager).to receive(:safe_write_to_file).with("/etc/udev/rules.d/90-ember-userfaultfd.rules", %(KERNEL=="userfaultfd", GROUP="ember", MODE="0660"\n))
    expect(manager).to receive(:r).with("udevadm", "control", "--reload")
    expect(manager).to receive(:r).with("udevadm", "trigger", "--name-match=userfaultfd")
    expect(manager).to receive(:r).with("udevadm", "settle")
    expect(manager).to receive(:r).with("sysctl", "-q", "-w", "vm.unprivileged_userfaultfd=0")
    expect_userfaultfd(gid: 990, mode: 0o20660)
    expect(manager).to receive(:safe_write_to_file).with("/etc/systemd/system/ember.slice", /MemoryAccounting=true/)
    expect(manager).to receive(:r).with("systemctl", "daemon-reload")
  end

  describe "#setup" do
    it "prepares the host and creates the slots that are not ready" do
      expect_host_prepared
      ready = [true, false, false]
      3.times do |index|
        slot = instance_double(Slot, ready?: ready[index])
        expect(Slot).to receive(:new).with(index, ip6_block: "2a01:4f8:120:9208:2::/79").and_return(slot)
        if ready[index]
          expect(slot).not_to receive(:create)
        else
          expect(slot).to receive(:create)
        end
      end
      expect(manager.setup).to eq({"slots" => 3, "created" => 2})
    end

    it "refuses a host without the cloud-hypervisor version embers run on" do
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(false)
      expect(FileUtils).not_to receive(:mkdir_p)
      expect { manager.setup }.to raise_error(RuntimeError, "cloud-hypervisor 53.0 is not installed")
    end

    it "refuses a kernel without /dev/userfaultfd" do
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(true)
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/ch-remote").and_return(true)
      expect(File).to receive(:exist?).with("/dev/userfaultfd").and_return(false)
      expect(FileUtils).not_to receive(:mkdir_p)
      expect { manager.setup }.to raise_error(RuntimeError, "/dev/userfaultfd is missing; embers need kernel 6.1 or later")
    end
  end

  describe "#restrict_userfaultfd" do
    before do
      allow(manager).to receive(:r)
      allow(manager).to receive(:safe_write_to_file)
    end

    it "fails when the device did not end up with the ember group" do
      expect_userfaultfd(gid: 0, mode: 0o20660)
      expect { manager.restrict_userfaultfd }.to raise_error(RuntimeError, "/dev/userfaultfd is not group ember with mode 0660")
    end

    it "fails when the device is open to others" do
      expect_userfaultfd(gid: 990, mode: 0o20666)
      expect { manager.restrict_userfaultfd }.to raise_error(RuntimeError, "/dev/userfaultfd is not group ember with mode 0660")
    end
  end
end

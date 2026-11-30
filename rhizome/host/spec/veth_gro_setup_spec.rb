# frozen_string_literal: true

require_relative "../lib/veth_gro_setup"

RSpec.describe VethGroSetup do
  subject(:vgs) { described_class.new }

  let(:marker) { described_class::MARKER }
  let(:lock) { instance_double(File) }
  let(:calls) { [] }

  def expect_lock
    expect(File).to receive(:open).with(described_class::LOCK_PATH, File::RDWR | File::CREAT).and_yield(lock)
    expect(lock).to receive(:flock).with(File::LOCK_EX) { calls << :lock }
  end

  def expect_ethtool
    expect(vgs).to receive(:_run_command).with("ethtool", "--version") { calls << :ethtool }
  end

  def expect_marker(created)
    expect(File).to receive(:exist?).with(marker) do
      calls << :marker
      created
    end
  end

  def expect_touch
    expect(FileUtils).to receive(:touch).with(marker) { calls << :touch }
  end

  def expect_gro(vm_name, state)
    expect(vgs).to receive(:_run_command).with("ip", "netns", "exec", vm_name, "ethtool", "-K", "vethi#{vm_name}", "gro", state) do
      calls << [:gro, vm_name, state]
    end
  end

  def expect_vms(*paths)
    expect(Dir).to receive(:glob).with("/sys/class/net/vetho*").and_return(paths)
  end

  describe ".maybe_enable_vm" do
    it "delegates to an instance" do
      instance = instance_double(described_class)
      expect(described_class).to receive(:new).and_return(instance)
      expect(instance).to receive(:maybe_enable_vm).with("vm1")

      described_class.maybe_enable_vm("vm1")
    end
  end

  describe "#install" do
    it "turns the marker on and enables GRO on every VM under the lock" do
      expect_ethtool
      expect_lock
      expect_marker(false)
      expect_touch
      expect_vms("/sys/class/net/vethovm1", "/sys/class/net/vethovm2")
      expect_gro("vm1", "on")
      expect_gro("vm2", "on")
      expect(FileUtils).not_to receive(:rm_f)

      vgs.install
      expect(calls).to eq([:ethtool, :lock, :marker, :touch, [:gro, "vm1", "on"], [:gro, "vm2", "on"]])
    end

    it "installs ethtool with apt when it is missing" do
      expect(vgs).to receive(:_run_command).with("ethtool", "--version").and_raise(Errno::ENOENT)
      expect(vgs).to receive(:_run_command).with("env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "-y", "install", "ethtool") { calls << :apt }
      expect_lock
      expect_marker(false)
      expect_touch
      expect_vms

      vgs.install
      expect(calls).to eq([:apt, :lock, :marker, :touch])
    end

    it "leaves the host alone when the apt install fails" do
      expect(vgs).to receive(:_run_command).with("ethtool", "--version").and_raise(Errno::ENOENT)
      expect(vgs).to receive(:_run_command).with("env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "-y", "install", "ethtool")
        .and_raise(CommandFail.new("apt failed", "", "E: Unable to locate package ethtool"))
      expect(FileUtils).not_to receive(:touch)
      expect(File).not_to receive(:open)

      expect { vgs.install }.to raise_error(CommandFail)
    end

    it "removes the marker when a VM that still exists fails" do
      expect_ethtool
      expect_lock
      expect_marker(false)
      expect_touch
      expect_vms("/sys/class/net/vethovm1")
      expect_gro("vm1", "on").and_raise(CommandFail.new("ethtool failed", "", "Operation not supported"))
      expect(vgs).to receive(:_run_command).with("ip", "-n", "vm1", "link", "show", "dev", "vethivm1", expect: [0, 1, 255])
        .and_return("2: vethivm1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n")
      expect(FileUtils).to receive(:rm_f).with(marker) { calls << :remove }

      expect { vgs.install }.to raise_error(CommandFail)
      expect(calls).to eq([:ethtool, :lock, :marker, :touch, [:gro, "vm1", "on"], :remove])
    end

    it "keeps a marker it did not create when a VM that still exists fails" do
      expect_ethtool
      expect_lock
      expect_marker(true)
      expect_touch
      expect_vms("/sys/class/net/vethovm1")
      expect_gro("vm1", "on").and_raise(CommandFail.new("ethtool failed", "", "Operation not supported"))
      expect(vgs).to receive(:_run_command).with("ip", "-n", "vm1", "link", "show", "dev", "vethivm1", expect: [0, 1, 255])
        .and_return("2: vethivm1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n")
      expect(FileUtils).not_to receive(:rm_f)

      expect { vgs.install }.to raise_error(CommandFail)
      expect(calls).to eq([:ethtool, :lock, :marker, :touch, [:gro, "vm1", "on"]])
    end
  end

  describe "#uninstall" do
    it "removes the marker and disables GRO on every VM under the lock" do
      expect_lock
      expect(FileUtils).to receive(:rm_f).with(marker) { calls << :remove }
      expect_vms("/sys/class/net/vethovm1")
      expect_gro("vm1", "off")

      vgs.uninstall
      expect(calls).to eq([:lock, :remove, [:gro, "vm1", "off"]])
    end
  end

  describe "#maybe_enable_vm" do
    it "enables GRO without the lock when the marker exists" do
      expect(File).to receive(:exist?).with(marker).and_return(true)
      expect(File).not_to receive(:open)
      expect_gro("vm1", "on")

      vgs.maybe_enable_vm("vm1")
    end

    it "does nothing without the marker" do
      expect(File).to receive(:exist?).with(marker).and_return(false)
      expect(vgs).not_to receive(:_run_command)

      vgs.maybe_enable_vm("vm1")
    end

    it "raises when GRO fails" do
      expect(File).to receive(:exist?).with(marker).and_return(true)
      expect_gro("vm1", "on").and_raise(CommandFail.new("ethtool failed", "", "Operation not supported"))

      expect { vgs.maybe_enable_vm("vm1") }.to raise_error(CommandFail)
    end
  end

  describe "#each_vm" do
    it "yields the VM names from the vetho end of each pair" do
      expect_vms("/sys/class/net/vethovm1", "/sys/class/net/vethovm2")

      expect { |b| vgs.each_vm(&b) }.to yield_successive_args("vm1", "vm2")
    end

    it "yields nothing without pairs" do
      expect_vms

      expect { |b| vgs.each_vm(&b) }.not_to yield_control
    end

    it "skips a pair deleted during its turn" do
      expect_vms("/sys/class/net/vethovm1", "/sys/class/net/vethovm2")
      expect(vgs).to receive(:_run_command).with("ip", "-n", "vm1", "link", "show", "dev", "vethivm1", expect: [0, 1, 255]).and_return("")
      seen = []

      vgs.each_vm do |vm_name|
        seen << vm_name
        raise CommandFail.new("ethtool failed", "", "Cannot find device") if vm_name == "vm1"
      end
      expect(seen).to eq(["vm1", "vm2"])
    end

    it "fails when a pair that still exists fails" do
      expect_vms("/sys/class/net/vethovm1")
      expect(vgs).to receive(:_run_command).with("ip", "-n", "vm1", "link", "show", "dev", "vethivm1", expect: [0, 1, 255])
        .and_return("2: vethivm1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n")

      expect { vgs.each_vm { raise CommandFail.new("ethtool failed", "", "Operation not supported") } }.to raise_error(CommandFail)
    end
  end
end

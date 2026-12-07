# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Vm::HostNexus do
  subject(:nx) { described_class.new(strand) }

  let(:vm_host) { create_ember_host }
  let(:strand) { Strand.create_with_id(vm_host, prog: "Vm::HostNexus", label: "wait") }
  let(:sshable) { nx.sshable }

  before { strand }

  it "records at assembly that a host is for embers" do
    expect(described_class.assemble("127.0.0.2", accepts_embers: true).subject.accepts_embers).to be true
    expect(described_class.assemble("127.0.0.3").subject.accepts_embers).to be false
  end

  it "skips hugepages on an ember host" do
    st = Strand.create_with_id(create_ember_host, prog: "Vm::HostNexus", label: "setup_veth_gro")
    expect { described_class.new(st).setup_veth_gro }.to hop("start", "SetupVethGro") {
      expect(it.strand_update_args[:stack].first["link"]).to eq(["Vm::HostNexus", "check_ember_host"])
    }
  end

  describe "#check_ember_host" do
    it "goes on when the host can hold embers" do
      expect { nx.check_ember_host }.to hop("setup_storage_backend")
    end

    it "refuses a host without an IPv6 /64 before rebooting it" do
      vm_host.update(net6: "2a01:4f8:173:1ed3::/112")
      expect { nx.check_ember_host }.to raise_error(RuntimeError, "#{vm_host.ubid} has no IPv6 /64 or larger for embers")
    end

    it "refuses a host with no memory to spare for slots" do
      vm_host.update(total_mem_gib: 8)
      expect { nx.check_ember_host }.to raise_error(RuntimeError, "#{vm_host.ubid} has too little memory for embers")
    end
  end

  describe "#prep_embers" do
    it "starts the slot setup" do
      expect(sshable).to receive(:d_check).with("ember_setup").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("ember_setup", "sudo", "timeout", "10m", "host/bin/ember", "setup",
        stdin: {"host" => vm_host.ember.host_config}.to_json)
      expect { nx.prep_embers }.to nap(5)
    end

    it "waits for the setup" do
      expect(sshable).to receive(:d_check).with("ember_setup").and_return("InProgress")
      expect { nx.prep_embers }.to nap(5)
    end

    it "learns the CPU signature once the slots are set up" do
      expect(sshable).to receive(:d_check).with("ember_setup").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("ember_setup")
      expect { nx.prep_embers }.to hop("learn_ember_signature")
    end

    it "logs a failed setup and runs it again" do
      expect(sshable).to receive(:d_check).with("ember_setup").and_return("Failed")
      expect(sshable).to receive(:d_logs).with("ember_setup", lines: 20).and_return("boom")
      expect(Clog).to receive(:emit).with("Retrying ember setup", ember_setup_failed: {vm_host_ubid: vm_host.ubid, logs: "boom"}).and_call_original
      expect(sshable).to receive(:d_run).with("ember_setup", "sudo", "timeout", "10m", "host/bin/ember", "setup",
        stdin: {"host" => vm_host.ember.host_config}.to_json)
      expect { nx.prep_embers }.to nap(60)
    end
  end

  it "learns the CPU signature" do
    expect(sshable).to receive(:_cmd).with("cat /proc/cpuinfo").and_return(<<~CPUINFO)
      vendor_id\t: AuthenticAMD
      cpu family\t: 25
      model\t\t: 97
      model name\t: AMD Ryzen 9 7950X3D
      stepping\t: 2
    CPUINFO
    expect { nx.learn_ember_signature }.to hop("start_slices")
    expect(vm_host.reload.ember_restore_signature).to eq("AuthenticAMD-25-97-2/#{Config.ember_ch_version}")
  end

  it "refuses a CPU it cannot identify" do
    expect(sshable).to receive(:_cmd).with("cat /proc/cpuinfo").and_return("CPU implementer\t: 0x41\nCPU part\t: 0xd0c\n")
    expect { nx.learn_ember_signature }.to raise_error(RuntimeError, "no vendor_id in /proc/cpuinfo of #{vm_host.ubid}")
    expect(vm_host.reload.ember_restore_signature).to eq("AuthenticAMD-25-97-2/53.0")
  end

  describe "after a reboot" do
    it "sets the slots up again" do
      expect(sshable).to receive(:available?).and_return(true)
      vm_host.update(last_boot_id: "xyz")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/reboot-host xyz").and_return "pqr\n"
      expect { nx.reboot }.to hop("prep_embers")
    end

    it "sets the slots up again after a reboot it did not ask for" do
      vm_host.update(last_boot_id: "xyz")
      expect(nx).to receive(:get_boot_id).and_return("pqr")
      expect { nx.check_boot_id }.to hop("prep_embers")
      expect(vm_host.reload.last_boot_id).to eq("pqr")
    end

    it "does so after SPDK is verified, too" do
      SpdkInstallation.create(vm_host_id: vm_host.id, version: "v1.0", allocation_weight: 100)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-spdk verify v1.0")
      expect { nx.verify_spdk }.to hop("prep_embers")
    end
  end
end

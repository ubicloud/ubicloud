# frozen_string_literal: true

require "spec_helper"
require_relative "../../../prog/vm/vm_host_slice_nexus"

RSpec.describe Prog::Vm::VmHostSliceNexus do
  subject(:nx) { described_class.new(strand) }

  let(:vm_host) { create_vm_host(total_cores: 4, used_cores: 1) }
  let(:vm_host_slice) {
    slice = VmHostSlice.create(
      vm_host:,
      name: "standard",
      family: "standard",
      is_shared: false,
      cores: 1,
      total_cpu_percent: 200,
      used_cpu_percent: 0,
      total_memory_gib: 4,
      used_memory_gib: 0,
    )
    Strand.create_with_id(slice, prog: "Prog::Vm::VmHostSliceNexus", label: "create")
    slice
  }
  let(:strand) { vm_host_slice.strand }
  let(:sshable) { nx.vm_host_slice.vm_host.sshable }
  let(:session) { Net::SSH::Connection::Session.allocate }

  def stub_available(available:)
    expect(sshable).to receive(:start_fresh_session).and_yield(session)
    expect(session).to receive(:_exec!).with("systemctl is-active standard.slice").and_return("active\nactive\n")
    expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.effective").and_return("2-3\n")
    expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_return(available ? "root\n" : "isolated\n")
  end

  before do
    vm_host_slice
    (0..15).each { |i|
      VmHostCpu.create(
        io: i < 2,
        vm_host_slice_id: (i == 2 || i == 3) ? vm_host_slice.id : nil,
      ) {
        it.vm_host_id = vm_host.id
        it.cpu_number = i
      }
    }
  end

  describe "#transaction_around_run?" do
    it "is false" do
      expect(nx.transaction_around_run?).to be false
    end
  end

  describe ".assemble" do
    it "gives a slice a strand that sets it up" do
      slice = VmHostSlice.create(vm_host:, name: "burstable", family: "burstable", is_shared: true, cores: 1, total_cpu_percent: 200, used_cpu_percent: 0, total_memory_gib: 4, used_memory_gib: 0)
      st = described_class.assemble(slice.id)
      expect(st.id).to eq(slice.id)
      expect(st.prog).to eq("Vm::VmHostSliceNexus")
      expect(st.label).to eq("prep")
    end
  end

  describe "#prep" do
    it "starts prep on NotStarted" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check prep_standard").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer sudo\\ host/bin/setup-slice\\ prep\\ standard.slice\\ 2-3 prep_standard", log: :on_error)

      expect { nx.prep }.to nap(1)
    end

    it "starts prep on Failed" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check prep_standard").and_return("Failed")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer sudo\\ host/bin/setup-slice\\ prep\\ standard.slice\\ 2-3 prep_standard", log: :on_error)

      expect { nx.prep }.to nap(1)
    end

    it "hops to wait" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check prep_standard").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --clean prep_standard", log: :on_error)

      expect { nx.prep }.to hop("wait")
    end

    it "do nothing on random result" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check prep_standard").and_return("foobar")

      expect { nx.prep }.to nap(1)
    end
  end

  describe "#wait" do
    it "naps for 6 hours" do
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "hops to start_after_host_reboot when signaled" do
      nx.incr_start_after_host_reboot
      expect(nx).to receive(:register_deadline).with(:wait, 5 * 60, message: "start after host reboot")
      expect { nx.wait }.to hop("start_after_host_reboot")
    end

    it "hops to unavailable when checkup finds slice unavailable" do
      nx.incr_checkup
      stub_available(available: false)
      expect(nx).to receive(:register_deadline).with("wait", 2 * 60, message: "become available")
      expect { nx.wait }.to hop("unavailable")
    end

    it "naps when checkup finds slice available" do
      nx.incr_checkup
      stub_available(available: true)
      expect { nx.wait }.to nap(6 * 60 * 60)
    end
  end

  describe "#destroy" do
    it "deletes resources and exits" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-slice delete standard.slice", log: :on_error)
      expect { nx.destroy }.to exit({"msg" => "vm_host_slice destroyed"})
        .and change { VmHost[vm_host.id].used_cores }.from(1).to(0)
      expect(vm_host_slice.exists?).to be false
    end

    it "exits without touching the host if its vm already deleted the slice" do
      vm_host_slice.return_resources_and_destroy
      expect { nx.destroy }.to exit({"msg" => "vm_host_slice destroyed by its vm"})
    end
  end

  describe "#start_after_host_reboot" do
    it "starts slice on the host and hops to wait" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-slice recreate-unpersisted standard.slice")
      expect { nx.start_after_host_reboot }.to hop("wait")
    end

    it "clears the semaphore when run outside a transaction" do
      strand.update(label: "start_after_host_reboot")
      nx.incr_start_after_host_reboot
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-slice recreate-unpersisted standard.slice")
      hop = nil
      nx.run { hop = it }
      expect(hop.new_label).to eq "wait"
      expect(Semaphore.where(strand_id: strand.id, name: "start_after_host_reboot").count).to eq 0
    end
  end

  describe "#unavailable" do
    it "hops to start_after_host_reboot when signaled" do
      nx.incr_start_after_host_reboot
      expect { nx.unavailable }.to hop("start_after_host_reboot")
      expect(Semaphore.where(strand_id: vm_host_slice.id, name: "checkup").count).to eq(1)
    end

    it "naps if slice is still unavailable" do
      stub_available(available: false)
      expect { nx.unavailable }.to nap(30)
    end

    it "hops to wait if slice is available" do
      nx.incr_checkup
      stub_available(available: true)
      expect { nx.unavailable }.to hop("wait")
      expect(Semaphore.where(strand_id: vm_host_slice.id, name: "checkup").count).to eq(0)
    end
  end

  describe "#available?" do
    before do
      expect(sshable).to receive(:start_fresh_session).and_yield(session)
      expect(session).to receive(:_exec!).with("systemctl is-active standard.slice").and_return("active\nactive\n").once
      expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.effective").and_return("2-3\n").once
    end

    it "succeeds if the partition status is root" do
      expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_return("root\n").once
      expect(nx.available?).to be true
    end

    it "succeeds if the partition status is member" do
      expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_return("member\n").once
      expect(nx.available?).to be true
    end

    it "fails on the incorrect partition status" do
      expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_return("isolated\n").once
      expect(nx.available?).to be false
    end

    it "fails when SSH fails during" do
      expect(session).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_raise(Sshable::SshError.new("ssh failed", "", "", nil, nil))
      expect(nx.available?).to be false
    end
  end
end

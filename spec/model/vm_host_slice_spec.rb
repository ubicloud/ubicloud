# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe VmHostSlice do
  subject(:vm_host_slice) do
    described_class.create(
      vm_host_id: vm_host.id,
      name: "standard",
      family: "standard",
      is_shared: false,
      cores: 1,
      total_cpu_percent: 200,
      used_cpu_percent: 0,
      total_memory_gib: 4,
      used_memory_gib: 0,
    )
  end

  let(:vm_host) { create_vm_host(total_cores: 4, total_cpus: 8, used_cores: 1) }

  before do
    (0..15).each { |i|
      VmHostCpu.create(
        vm_host_id: vm_host.id,
        cpu_number: i,
        io: i < 2,
        vm_host_slice_id: (i == 2 || i == 3) ? vm_host_slice.id : nil,
      )
    }
  end

  describe "enforce object is valid" do
    it "validates name and family" do
      slice = described_class.new
      slice.enabled = true
      slice.is_shared = false
      slice.cores = 1
      slice.total_cpu_percent = 200
      slice.used_cpu_percent = 0
      slice.total_memory_gib = 8
      slice.used_memory_gib = 0
      slice.vm_host_id = vm_host.id

      expect(slice.valid?).to be false
      expect(slice.errors).to eq(name: ["is not present"], family: ["is not present"])

      slice.name = ""
      slice.family = ""
      expect(slice.valid?).to be false
      expect(slice.errors).to eq(name: ["is not present"], family: ["is not present"])

      slice.family = "standard"

      slice.name = "user"
      expect(slice.valid?).to be false
      expect(slice.errors).to eq(name: ["cannot be 'user' or 'system'"])

      slice.name = "system"
      expect(slice.valid?).to be false
      expect(slice.errors).to eq(name: ["cannot be 'user' or 'system'"])

      slice.name = "system-standard"
      expect(slice.valid?).to be false
      expect(slice.errors).to eq(name: ["cannot contain a hyphen (-)"])

      slice.name = "standard"
      expect(slice.valid?).to be true
    end
  end

  describe ".create_with_allowed_cpus" do
    it "creates a slice on the given cpus" do
      slice = described_class.create_with_allowed_cpus("standard_two", vm_host, family: "standard", allowed_cpus: [4, 5], memory_gib: 4)
      expect(slice.name).to eq("standard_two")
      expect(slice.family).to eq("standard")
      expect(slice.allowed_cpus_cgroup).to eq("4-5")
      expect(slice.cores).to eq(1)
      expect(slice.total_cpu_percent).to eq(200)
      expect(slice.used_cpu_percent).to eq(0)
      expect(slice.total_memory_gib).to eq(4)
      expect(slice.used_memory_gib).to eq(0)
      expect(slice.enabled).to be(false)
      expect(slice.is_shared).to be(false)
      expect(slice.ubid[..1]).to eq("vs")
      expect(slice.vm_host.id).to eq(vm_host.id)
      expect(slice.strand).to be_nil
    end

    it "creates a shared slice" do
      slice = described_class.create_with_allowed_cpus("burstable", vm_host, family: "burstable", allowed_cpus: [4, 5], memory_gib: 4, is_shared: true)
      expect(slice.is_shared).to be(true)
    end

    it "creates nothing if the cpus are taken" do
      expect {
        described_class.create_with_allowed_cpus("standard_two", vm_host, family: "standard", allowed_cpus: [3, 4], memory_gib: 4)
      }.to raise_error(RuntimeError, "Not enough CPUs available.")
      expect(described_class.where(name: "standard_two").count).to eq(0)
    end
  end

  describe "#allowed_cpus_cgroup" do
    it "returns the correct allowed_cpus_cgroup" do
      expect(vm_host_slice.allowed_cpus_cgroup).to eq("2-3")
    end

    it "returns the correct allowed_cpus_group if we have multiple disjoint cpus" do
      VmHostCpu.where(
        vm_host_id: vm_host.id,
        cpu_number: [2, 3, 6, 11, 12, 13],
      ).update(vm_host_slice_id: vm_host_slice.id)
      expect(vm_host_slice.allowed_cpus_cgroup).to eq("2-3,6,11-13")
    end
  end

  describe "#set_allowed_cpus" do
    it "sets the allowed cpus when cpu/core ratio is 2" do
      vm_host.update(total_cpus: 8, total_cores: 4)
      vm_host_slice.set_allowed_cpus([4, 5])
      expect(vm_host_slice.cores).to eq(1)
      expect(vm_host_slice.total_cpu_percent).to eq(200)
    end

    it "sets the allowed cpus when cpu/core ratio is 1" do
      vm_host.update(total_cpus: 8, total_cores: 8)
      vm_host_slice.set_allowed_cpus([4, 5, 6, 7])
      expect(vm_host_slice.cores).to eq(4)
      expect(vm_host_slice.total_cpu_percent).to eq(400)
    end

    it "raises an error if not enough cpus are available" do
      expect {
        vm_host_slice.set_allowed_cpus([2, 3, 4])
      }.to raise_error("Not enough CPUs available.")
    end
  end

  describe "#inhost_name" do
    it "returns the correct inhost_name" do
      expect(vm_host_slice.inhost_name).to eq("standard.slice")
    end
  end

  describe "availability monitoring" do
    let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate} }

    it "checks pulse" do
      Strand.create_with_id(vm_host_slice, prog: "Vm::VmHostSliceNexus", label: "wait")
      pulse = {
        reading: "down",
        reading_rpt: 5,
        reading_chg: Time.now - 30,
      }

      expect(session[:ssh_session]).to receive(:_exec!).with("systemctl is-active standard.slice").and_return("active\nactive\n").once
      expect(session[:ssh_session]).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.effective").and_return("2-3\n").once
      expect(session[:ssh_session]).to receive(:_exec!).with("cat /sys/fs/cgroup/standard.slice/cpuset.cpus.partition").and_return("root\n").once
      expect(vm_host_slice.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")

      expect(session[:ssh_session]).to receive(:_exec!).with("systemctl is-active standard.slice").and_return("active\ninactive\n").once
      expect(vm_host_slice.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
      expect(Semaphore.where(strand_id: vm_host_slice.id, name: "checkup").count).to eq(1)

      expect(session[:ssh_session]).to receive(:_exec!).and_raise Sshable::SshError
      expect(vm_host_slice.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
      expect(Semaphore.where(strand_id: vm_host_slice.id, name: "checkup").count).to eq(1)
    end

    [IOError.new("closed stream"), Errno::ECONNRESET.new("recvfrom(2)")].each do |ex|
      it "reraises the exception for exception class: #{ex.class}" do
        expect(session[:ssh_session]).to receive(:_exec!).and_raise(ex)
        expect { vm_host_slice.check_pulse(session:, previous_pulse: "notnil") }.to raise_error(ex)
      end
    end
  end
end

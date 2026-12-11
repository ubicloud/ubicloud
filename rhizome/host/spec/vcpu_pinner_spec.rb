# frozen_string_literal: true

require_relative "../lib/vcpu_pinner"

RSpec.describe VcpuPinner do
  subject(:pinner) { described_class.new("vm6mh19c", "2,130,64,192") }

  let(:vcpus) { {3 => 1003, 2 => 1002, 1 => 1001, 0 => 1000} }

  describe "#initialize" do
    it "rejects an invalid vm name" do
      expect { described_class.new("foo", "2") }.to raise_error(/invalid vm name/)
      expect { described_class.new("vm6/mh9c", "2") }.to raise_error(/invalid vm name/)
    end

    it "rejects an invalid cpu list" do
      expect { described_class.new("vm6mh19c", "2;reboot") }.to raise_error(/invalid cpu list/)
      expect { described_class.new("vm6mh19c", "2-5") }.to raise_error(/invalid cpu list/)
      expect { described_class.new("vm6mh19c", "") }.to raise_error(/invalid cpu list/)
    end
  end

  describe "#pin" do
    it "pins the thread of each vCPU to its host cpu" do
      expect(pinner).to receive(:wait_for_vcpus).and_return(vcpus)
      [[2, 1000], [130, 1001], [64, 1002], [192, 1003]].each do |cpu, tid|
        expect(pinner).to receive(:_run_command).with("taskset", "-pc", cpu.to_s, tid.to_s)
      end
      pinner.pin
    end

    it "fails if the vm has more vCPUs" do
      expect(pinner).to receive(:wait_for_vcpus).and_return(vcpus.merge(4 => 1004))
      expect { pinner.pin }.to raise_error RuntimeError, "vm6mh19c has 5 vCPUs, expected 4"
    end
  end

  describe "#wait_for_vcpus" do
    it "waits until QEMU has created the thread of each vCPU" do
      expect(pinner).to receive(:main_pid).and_return(0, 999, 999)
      expect(pinner).to receive(:vcpu_threads).with(0).and_return({})
      expect(pinner).to receive(:vcpu_threads).with(999).and_return(vcpus.slice(0, 1), vcpus)
      expect(pinner).to receive(:sleep).with(1).twice
      expect(pinner.wait_for_vcpus).to eq(vcpus)
    end
  end

  describe "#main_pid" do
    it "returns the systemd MainPID of the vm" do
      expect(pinner).to receive(:_run_command).with("systemctl", "show", "-p", "MainPID", "--value", "vm6mh19c.service").and_return("12345\n")
      expect(pinner.main_pid).to eq(12345)
    end
  end

  describe "#vcpu_threads" do
    it "maps the index of each vCPU to its thread, skipping other threads and vanished ones" do
      expect(Dir).to receive(:glob).with("/proc/999/task/*").and_return(
        ["/proc/999/task/999", "/proc/999/task/1001", "/proc/999/task/1000", "/proc/999/task/1002", "/proc/999/task/1003"],
      )
      expect(File).to receive(:read).with("/proc/999/task/999/comm").and_return("qemu-system-x86\n")
      expect(File).to receive(:read).with("/proc/999/task/1001/comm").and_return("CPU 1/KVM\n")
      expect(File).to receive(:read).with("/proc/999/task/1000/comm").and_return("CPU 0/KVM\n")
      expect(File).to receive(:read).with("/proc/999/task/1002/comm").and_return("call_rcu\n")
      expect(File).to receive(:read).with("/proc/999/task/1003/comm").and_raise(Errno::ENOENT)
      expect(pinner.vcpu_threads(999)).to eq({1 => 1001, 0 => 1000})
    end
  end
end

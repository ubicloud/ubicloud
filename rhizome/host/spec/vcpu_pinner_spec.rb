# frozen_string_literal: true

require_relative "../lib/vcpu_pinner"

RSpec.describe VcpuPinner do
  subject(:pinner) { described_class.new("vm6mh19c", "2,130,64,192") }

  let(:vcpus) {
    (0..3).map { |i| {"cpu-index" => i, "thread-id" => 1000 + i} }.reverse
  }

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

  describe "#qmp" do
    it "talks to the QMP socket of the vm" do
      expect(Qmp).to receive(:new).with("/vm/vm6mh19c/qmp.sock").and_call_original
      first = pinner.qmp
      expect(pinner.qmp).to be(first)
    end
  end

  describe "#pin" do
    it "pins the thread of each vCPU to its host cpu" do
      expect(pinner.qmp).to receive(:query_cpus_fast).and_return(vcpus)
      [[2, 1000], [130, 1001], [64, 1002], [192, 1003]].each do |cpu, tid|
        expect(pinner).to receive(:_run_command).with("taskset", "-pc", cpu.to_s, tid.to_s)
      end
      pinner.pin
    end

    it "waits until QEMU answers on QMP" do
      expect(pinner.qmp).to receive(:query_cpus_fast).and_raise(Errno::ENOENT).ordered
      expect(pinner.qmp).to receive(:query_cpus_fast).and_raise(Qmp::Error, "QMP timed out after 5 seconds").ordered
      expect(pinner.qmp).to receive(:query_cpus_fast).and_return(vcpus).ordered
      expect(pinner).to receive(:sleep).with(1).twice
      allow(pinner).to receive(:_run_command)
      pinner.pin
    end

    it "fails if the vm has another number of vCPUs" do
      expect(pinner.qmp).to receive(:query_cpus_fast).and_return(vcpus.take(2))
      expect { pinner.pin }.to raise_error RuntimeError, "vm6mh19c has 2 vCPUs, expected 4"
    end
  end
end

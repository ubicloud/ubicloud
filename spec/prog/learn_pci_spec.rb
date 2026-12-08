# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::LearnPci do
  describe "#learn_devices" do
    let(:nvidia_gpu_with_audio) do
    end

    it "exits, saving model instances" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 10de::").and_return(<<EOS)
Slot:	01:00.0
Class:	0300
Vendor:	10de
Device:	27b0
SVendor:	10de
SDevice:	16fa
Rev:	a1
NUMANode:	1
IOMMUGroup:	13

Slot:	01:00.1
Class:	0403
Vendor:	10de
Device:	22bc
SVendor:	10de
SDevice:	16fa
Rev:	a1
IOMMUGroup:	13
EOS
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 15b3:1023").and_return("")
      expect { lp.start }.to hop("learn_gpu_partitions").and change {
        PciDevice.map { {vm_host_id: it.vm_host_id, slot: it.slot, device_class: it.device_class, vendor: it.vendor, device: it.device, numa_node: it.numa_node, iommu_group: it.iommu_group, vm_id: it.vm_id} }.sort_by { it[:slot] }
      }.from(
        [],
      ).to(
        [
          {vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "10de", device: "27b0", numa_node: 1, iommu_group: 13, vm_id: nil},
          {vm_host_id: vmh.id, slot: "01:00.1", device_class: "0403", vendor: "10de", device: "22bc", numa_node: nil, iommu_group: 13, vm_id: nil},
        ],
      )
    end

    it "exits, updating existing model instances" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "dc", vendor: "vd", device: "dv", numa_node: 0, iommu_group: 3)
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 10de::").and_return(<<EOS)
Slot:	01:00.0
Class:	0300
Vendor:	10de
Device:	27b0
SVendor:	10de
SDevice:	16fa
Rev:	a1
IOMMUGroup:	13

Slot:	01:00.1
Class:	0403
Vendor:	10de
Device:	22bc
SVendor:	10de
SDevice:	16fa
Rev:	a1
IOMMUGroup:	13
EOS
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 15b3:1023").and_return("")
      expect { lp.start }.to hop("learn_gpu_partitions").and change {
        PciDevice.map { {vm_host_id: it.vm_host_id, slot: it.slot, device_class: it.device_class, vendor: it.vendor, device: it.device, numa_node: it.numa_node, iommu_group: it.iommu_group, vm_id: it.vm_id} }.sort_by { it[:slot] }
      }.from(
        [{vm_host_id: vmh.id, slot: "01:00.0", device_class: "dc", vendor: "vd", device: "dv", numa_node: 0, iommu_group: 3, vm_id: nil}],
      ).to(
        [
          {vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "10de", device: "27b0", numa_node: nil, iommu_group: 13, vm_id: nil},
          {vm_host_id: vmh.id, slot: "01:00.1", device_class: "0403", vendor: "10de", device: "22bc", numa_node: nil, iommu_group: 13, vm_id: nil},
        ],
      )
    end

    it "ignores devices without iommu group" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 10de::").and_return(<<EOS)
Slot:	01:00.0
Class:	0300
Vendor:	10de
Device:	27b0
SVendor:	10de
SDevice:	16fa
Rev:	a1
EOS
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 15b3:1023").and_return("")
      expect(lp.learn_devices).to eq([[], {}])
    end

    def expect_b300_devices(lp)
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 10de::").and_return(<<EOS)
Slot:	06:00.0
Class:	0302
Vendor:	10de
Device:	3182
NUMANode:	0
IOMMUGroup:	26

Slot:	1c:00.0
Class:	0302
Vendor:	10de
Device:	3182
NUMANode:	1
IOMMUGroup:	104
EOS
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 15b3:1023").and_return(<<EOS)
Slot:	03:00.0
Class:	0200
Vendor:	15b3
Device:	1023
NUMANode:	0
IOMMUGroup:	26

Slot:	19:00.0
Class:	0207
Vendor:	15b3
Device:	1023
NUMANode:	1
IOMMUGroup:	101

Slot:	a3:00.0
Class:	0207
Vendor:	15b3
Device:	1023
NUMANode:	1
IOMMUGroup:	90
EOS
      expect(lp.sshable).to receive(:_cmd).with("realpath /sys/bus/pci/devices/*").and_return(<<EOS)
/sys/devices/pci0000:00/0000:00:01.1
/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0
/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/0000:02:00.0
/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/0000:02:00.0/0000:03:00.0
/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/0000:02:02.0
/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/0000:02:02.0/0000:04:00.0/0000:05:00.0/0000:06:00.0
/sys/devices/pci0000:14/0000:14:02.0/0000:15:00.0/0000:16:00.0/0000:17:00.0/0000:18:00.0/0000:19:00.0
/sys/devices/pci0000:14/0000:14:02.0/0000:15:00.0/0000:16:00.0/0000:17:00.0/0000:18:02.0/0000:1a:00.0/0000:1b:00.0/0000:1c:00.0
/sys/devices/pci0000:a0/0000:a0:01.1/0000:a1:00.0/0000:a2:00.0/0000:a3:00.0
EOS
    end

    it "pairs each ConnectX-8 with the GPU behind the same ConnectX-8 switch, and learns only those ConnectX-8s" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect_b300_devices(lp)
      records, gpu_slots = lp.learn_devices
      expect(records.map { [it.slot, it.device_class, it.iommu_group] }).to eq([["06:00.0", "0302", "26"], ["1c:00.0", "0302", "104"], ["03:00.0", "0200", "26"], ["19:00.0", "0207", "101"]])
      expect(gpu_slots).to eq("03:00.0" => "06:00.0", "19:00.0" => "1c:00.0")
    end

    it "saves the ConnectX-8s with the GPUs they are paired with, also when the GPUs were learned before" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      gpu = PciDevice.create(vm_host_id: vmh.id, slot: "1c:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 1, iommu_group: 104)
      expect_b300_devices(lp)
      expect { lp.start }.to hop("learn_gpu_partitions")
      expect(vmh.pci_devices_dataset.to_hash(:slot, :gpu_id)).to eq(
        "06:00.0" => nil,
        "1c:00.0" => nil,
        "03:00.0" => vmh.pci_devices_dataset.first(slot: "06:00.0").id,
        "19:00.0" => gpu.id,
      )
    end

    it "can raise a data parse error" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      lp = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect(lp.sshable).to receive(:_cmd).with("/usr/bin/lspci -vnmm -d 10de::").and_return(<<EOS)
Slot:	01:00.0
Class:	0300
Device:	27b0
SVendor:	10de
SDevice:	16fa
Rev:	a1
IOMMUGroup:	13
EOS

      expect { lp.learn_devices }.to raise_error RuntimeError, "BUG: lspci parse failed"
    end
  end

  describe "#learn_gpu_partitions" do
    let(:lp) { described_class.new(Strand.new(stack: [{"subject_id" => Prog::Vm::HostNexus.assemble("::1").id}])) }

    it "pushes the GPU partitions program" do
      expect { lp.learn_gpu_partitions }.to hop("start", "LearnGpuPartitions")
    end

    it "exits once LearnGpuPartitions has returned" do
      lp.strand.retval = {"msg" => "learned GPU partitions"}
      expect { lp.learn_gpu_partitions }.to exit({"msg" => "created PciDevice records"})
    end
  end
end

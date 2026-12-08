# frozen_string_literal: true

class Prog::LearnPci < Prog::Base
  subject_is :sshable, :vm_host

  REQUIRED_KEYS = ["Slot", "Class", "Vendor", "Device"]
  PciDeviceRecord = Struct.new(:slot, :device_class, :vendor, :device, :numa_node, :iommu_group) do
    def self.parse_all(lspci_str)
      out = []
      lspci_str.strip.split(/^\n+/).each do |dev_str|
        dev_h = dev_str.split("\n").to_h { |e| e.split(":\t") }
        fail "BUG: lspci parse failed" unless REQUIRED_KEYS.all? { |s| dev_h.key? s }
        next unless dev_h.key? "IOMMUGroup"

        out << PciDeviceRecord.new(dev_h["Slot"], dev_h["Class"], dev_h["Vendor"], dev_h["Device"], dev_h["NUMANode"], dev_h["IOMMUGroup"])
      end
      out.freeze
    end
  end

  def learn_devices
    nvidia = PciDeviceRecord.parse_all(sshable.cmd("/usr/bin/lspci -vnmm -d 10de::"))
    connectx8 = PciDeviceRecord.parse_all(sshable.cmd("/usr/bin/lspci -vnmm -d 15b3:1023"))
    gpu_slots = connectx8.empty? ? {} : gpu_slots_by_nic_slot(nvidia, connectx8)

    [nvidia + connectx8.select { gpu_slots.key?(it.slot) }, gpu_slots]
  end

  def gpu_slots_by_nic_slot(nvidia, nics)
    paths = sshable.cmd("realpath /sys/bus/pci/devices/*").split("\n").to_h do |path|
      chain = path.split("/").grep(/\A\h{4,}:\h{2}:\h{2}\.\h\z/).map { it.delete_prefix("0000:") }
      [chain.last, chain]
    end
    gpus = nvidia.select { PciDevice::GPU_CLASSES.include?(it.device_class) }

    chain_of = ->(slot) { paths.fetch(slot.delete_prefix("0000:")) }

    nics.each_with_object({}) do |nic, gpu_slots|
      switch = chain_of.call(nic.slot)[-3]
      paired = gpus.select { chain_of.call(it.slot).include?(switch) }
      gpu_slots[nic.slot] = paired.first.slot if paired.one?
    end
  end

  label def start
    records, gpu_slots = learn_devices

    records.each do |rec|
      pci = PciDevice.new(
        vm_host_id: vm_host.id,
        slot: rec.slot,
        device_class: rec.device_class,
        vendor: rec.vendor,
        device: rec.device,
        numa_node: rec.numa_node,
        iommu_group: rec.iommu_group,
      )
      pci.skip_auto_validations(:unique) do
        pci.insert_conflict(target: [:vm_host_id, :slot],
          update: {
            device_class: Sequel[:excluded][:device_class],
            vendor: Sequel[:excluded][:vendor],
            device: Sequel[:excluded][:device],
            numa_node: Sequel[:excluded][:numa_node],
            iommu_group: Sequel[:excluded][:iommu_group],
          }).save_changes
      end
    end

    devices = vm_host.pci_devices_dataset
    gpu_slots.each do |nic_slot, gpu_slot|
      devices.where(slot: nic_slot).update(gpu_id: devices.where(slot: gpu_slot).select(:id))
    end

    hop_learn_gpu_partitions
  end

  label def learn_gpu_partitions
    pop "created PciDevice records" if retval&.dig("msg") == "learned GPU partitions"

    push Prog::LearnGpuPartitions
  end
end

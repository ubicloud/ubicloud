# frozen_string_literal: true

require_relative "../lib/system_parser"

class Prog::LearnStorage < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :format_storage

  HOST_RESERVED_GIB = 5
  LOG_RESERVED_GIB = 20
  DATA_DISK_RESERVED_GIB = 3

  def make_model_instances
    devices = SystemParser.extract_disk_info_from_df(sshable.cmd("df -B1 --output=source,target,size,avail"))
    rec = SystemParser.extract_disk_info_from_df(sshable.cmd("df -B1 --output=source,target,size,avail /var/storage")).first
    sds = [StorageDevice.new(
      vm_host_id: vm_host.id, name: "DEFAULT",
      available_storage_gib: [rec.avail_gib - HOST_RESERVED_GIB - LOG_RESERVED_GIB, 0].max,
      total_storage_gib: rec.size_gib,
      unix_device_list: find_underlying_unix_device_ids(rec.unix_device),
    )]

    devices.each do |rec|
      next unless (name = rec.optional_name)

      sds << StorageDevice.new(
        vm_host_id: vm_host.id, name:,
        available_storage_gib: [rec.avail_gib - DATA_DISK_RESERVED_GIB, 0].max,
        total_storage_gib: rec.size_gib,
        unix_device_list: find_underlying_unix_device_ids(rec.unix_device),
      )
    end

    sds
  end

  def find_underlying_unix_device_ids(unix_device)
    device_names = find_underlying_unix_device_names(unix_device)
    device_names.map { |device_name| StorageDevice.convert_device_name_to_device_id(sshable, device_name) }
  end

  def find_underlying_unix_device_names(unix_device)
    if unix_device.start_with?("/dev/md")
      SystemParser.extract_underlying_raid_devices_from_mdstat(sshable.cmd("cat /proc/mdstat"), unix_device)
    elsif unix_device.start_with?("/dev/mapper/")
      disks = sshable.cmd("lsblk -nrso NAME,TYPE :unix_device", unix_device:).each_line.filter_map {
        name, type = it.split
        name if type == "disk"
      }.uniq
      fail "BUG: no disks found under #{unix_device}" if disks.empty?

      disks
    else
      [unix_device.delete_prefix("/dev/")]
    end
  end

  def transaction_around_run?
    false
  end

  label def start
    sshable.cmd("sudo host/bin/format-storage-disks") if format_storage

    storage_devices = make_model_instances

    start_transaction do
      storage_devices.each do |sd|
        sd.skip_auto_validations(:unique) do
          sd.insert_conflict(target: [:vm_host_id, :name],
            update: {
              total_storage_gib: Sequel[:excluded][:total_storage_gib],
              available_storage_gib: Sequel[:excluded][:available_storage_gib],
            }).save_changes
        end
      end

      pop("created StorageDevice records")
    end
  end
end

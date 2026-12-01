# frozen_string_literal: true

Sequel.migration do
  up do
    default = from(:storage_device).where(name: "DEFAULT")
    short = default.where { available_storage_gib < 20 }.select_map([:vm_host_id, :available_storage_gib])
    unless short.empty?
      raise "DEFAULT storage devices with less than 20 GiB available: #{short.map { |id, gib| "vm_host #{id} (#{gib} GiB)" }.join(", ")}"
    end

    default.update(available_storage_gib: Sequel[:available_storage_gib] - 20)
  end

  down do
    from(:storage_device).where(name: "DEFAULT").update(available_storage_gib: Sequel[:available_storage_gib] + 20)
  end
end

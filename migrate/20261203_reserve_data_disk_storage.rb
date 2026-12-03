# frozen_string_literal: true

Sequel.migration do
  up do
    data = from(:storage_device).exclude(name: "DEFAULT")
    short = data.where { available_storage_gib < 3 }.select_map([:vm_host_id, :name, :available_storage_gib])
    unless short.empty?
      raise "Non-DEFAULT storage devices with less than 3 GiB available: #{short.map { |id, name, gib| "vm_host #{id} #{name} (#{gib} GiB)" }.join(", ")}"
    end

    data.update(available_storage_gib: Sequel[:available_storage_gib] - 3)
  end

  down do
    from(:storage_device).exclude(name: "DEFAULT").update(available_storage_gib: Sequel[:available_storage_gib] + 3)
  end
end

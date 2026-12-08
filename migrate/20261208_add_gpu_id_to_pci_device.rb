# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:pci_device) do
      add_foreign_key :gpu_id, :pci_device, type: :uuid, on_delete: :set_null
    end
  end
end

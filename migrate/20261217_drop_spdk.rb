# frozen_string_literal: true

Sequel.migration do
  revert do
    alter_table(:vm_storage_volume) do
      add_foreign_key :spdk_installation_id, :spdk_installation, type: :uuid
      add_column :use_bdev_ubi, :bool, null: false, default: false
      add_index :spdk_installation_id # rubocop:disable Sequel/ConcurrentIndex
    end
  end
end

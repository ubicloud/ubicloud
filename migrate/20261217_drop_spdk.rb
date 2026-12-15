# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:vm_storage_volume) do
      drop_column :spdk_installation_id
      drop_column :use_bdev_ubi
    end

    drop_table(:spdk_installation)
  end

  down do
    create_table(:spdk_installation) do
      column :id, :uuid, primary_key: true
      column :version, :text, null: false
      column :allocation_weight, :integer, null: false
      column :created_at, :timestamptz, null: false, default: Sequel.function(:now)
      foreign_key :vm_host_id, :vm_host, type: :uuid
      column :cpu_count, :integer, null: false, default: 2
      column :hugepages, :integer, null: false, default: 2
      unique [:vm_host_id, :version]
    end

    alter_table(:vm_storage_volume) do
      add_foreign_key :spdk_installation_id, :spdk_installation, type: :uuid
      add_column :use_bdev_ubi, :bool, null: false, default: false
      add_index :spdk_installation_id # rubocop:disable Sequel/ConcurrentIndex
    end
  end
end

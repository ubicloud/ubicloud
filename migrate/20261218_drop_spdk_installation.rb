# frozen_string_literal: true

Sequel.migration do
  revert do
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
  end
end

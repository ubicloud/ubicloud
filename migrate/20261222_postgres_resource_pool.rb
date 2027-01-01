# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_resource_pool) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 726) # UBID.to_base32_n("pp") => 726
      foreign_key :project_id, :project, type: :uuid, null: false
      foreign_key :location_id, :location, type: :uuid, null: false
      column :vm_size, :text, collate: '"C"', null: false
      column :version, :text, collate: '"C"', null: false
      column :hostname_version, :text, collate: '"C"', null: false
      column :size, :integer, null: false
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      unique [:project_id, :location_id, :vm_size, :version, :hostname_version]
      constraint(:postgres_resource_pool_size_check) { size >= 0 }
      constraint(:postgres_resource_pool_hostname_version_check, hostname_version: %w[v1 v2 v3])
    end

    alter_table(:postgres_resource) do
      add_foreign_key :pool_id, :postgres_resource_pool, type: :uuid
    end
  end
end

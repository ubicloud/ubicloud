# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:ember_template) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 410) # UBID.to_base32_n("ct")
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :location_id, :location, type: :uuid, null: false
      column :arch, :text, collate: '"C"', null: false
      constraint(:ember_template_arch_check, arch: %w[x64 arm64])
      column :restore_signature, :text, collate: '"C"', null: false
      column :workload, :text, collate: '"C"', null: false
      column :version, :text, collate: '"C"', null: false
      column :root_image, :text, collate: '"C"', null: false
      column :data_image, :text, collate: '"C"', null: false
      column :ch_version, :text, collate: '"C"', null: false
      column :memory_mib, Integer, null: false, default: 384
      column :vcpus, Integer, null: false, default: 1
      column :state, :text, collate: '"C"', null: false, default: "building"
      constraint(:ember_template_state_check, state: %w[building ready retired failed])

      index [:location_id, :workload, :version, :restore_signature, :state],
        name: "ember_template_placement_idx"
    end

    create_table(:ember_template_host) do
      foreign_key :ember_template_id, :ember_template, type: :uuid, null: false, on_delete: :cascade
      foreign_key :vm_host_id, :vm_host, type: :uuid, null: false, on_delete: :cascade
      column :state, :text, collate: '"C"', null: false, default: "building"
      constraint(:ember_template_host_state_check, state: %w[building ready failed])
      primary_key [:ember_template_id, :vm_host_id]
      index [:vm_host_id], name: "ember_template_host_vm_host_id_idx"
    end
  end
end

# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_ember_strike) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_uuid)
      column :ip, :inet, null: false
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      index [:ip, :created_at]
    end
  end
end

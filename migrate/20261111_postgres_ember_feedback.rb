# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_ember_feedback) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_uuid)
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      column :name, :text
      column :email, :text
      column :message, :text, null: false
      column :ip, :inet, null: false
    end
  end
end

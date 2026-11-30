# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_ember_ban) do
      column :address, :cidr, primary_key: true
      column :expires_at, :timestamptz, null: false
      column :reason, :text
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
    end
  end
end

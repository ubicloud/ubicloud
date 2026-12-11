# frozen_string_literal: true

Sequel.migration do
  change do
    create_table :admin_account_identities do
      column :id, :uuid, primary_key: true, default: Sequel.lit("gen_random_uuid()")
      foreign_key :account_id, :admin_account, null: false, type: :uuid, on_delete: :cascade
      String :provider, null: false
      String :uid, null: false
      column :created_at, :timestamptz, null: false, default: Sequel.lit("now()")
      unique [:provider, :uid]
    end
  end
end

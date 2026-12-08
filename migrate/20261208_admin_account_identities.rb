# frozen_string_literal: true

Sequel.migration do
  change do
    create_table :admin_account_identities do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 474) # UBID.to_base32_n("et") => 474
      foreign_key :account_id, :admin_account, null: false, type: :uuid, on_delete: :cascade
      String :provider, null: false
      String :uid, null: false
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      unique [:provider, :uid]
      index :account_id
    end
  end
end

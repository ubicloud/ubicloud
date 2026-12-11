# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:prepayment) do
      # UBID.to_base32_n("pp") => 726
      uuid :id, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 726)
      Time :created_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :project_id, :project, type: :uuid, null: false
      String :name, null: false
      Numeric :initial_amount, null: false
      Numeric :amount, null: false
      String :stripe_payment_intent_id, null: false, unique: true

      constraint(:prepayment_initial_amount_range) { initial_amount > 0 }
      constraint(:prepayment_amount_range) { amount >= 0 }

      index :project_id
    end
  end
end

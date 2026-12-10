# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:location) do
      add_column :state, :text, collate: '"C"', null: false, default: "ready"
      add_column :state_message, :text
      add_constraint(:location_state_check, state: %w[checking ready failed])
      add_constraint(:location_failed_message_check, Sequel.lit("state <> 'failed' OR state_message IS NOT NULL"))
    end
  end
end

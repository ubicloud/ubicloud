# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    alter_table(:usage_alert) do
      add_index :project_id, unique: true, where: {cutoff: true}, name: :usage_alert_project_id_cutoff_uidx, concurrently: true
    end
  end
end

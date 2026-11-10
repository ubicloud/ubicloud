# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_timeline) do
      add_column :backup_inprogress_server_id, :uuid
      add_column :backup_from_standby, :boolean, null: false, default: false
    end
  end
end

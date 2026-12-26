# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_server) do
      add_column :synchronous_standby_ids, "uuid[]"
      add_column :fenced_standby_lsns, :jsonb
    end
  end
end

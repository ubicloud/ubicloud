# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_lsn_monitor) do
      add_column :observed_at, :timestamptz
    end
  end
end

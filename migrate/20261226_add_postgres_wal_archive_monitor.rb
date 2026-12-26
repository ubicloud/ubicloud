# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_wal_archive_monitor, unlogged: true) do
      column :postgres_timeline_id, :uuid, primary_key: true, null: false
      column :archived_until, :timestamptz, null: false
    end
  end
end

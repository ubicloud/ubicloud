# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:page) do
      add_column :acknowledged_at, :timestamptz
      add_column :acknowledged_by, :text, collate: '"C"'
    end
  end
end

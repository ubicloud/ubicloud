# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_ember) do
      add_column :host_label, :text, collate: '"C"'
    end
  end
end

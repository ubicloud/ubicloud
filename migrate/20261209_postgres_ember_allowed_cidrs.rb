# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_ember) do
      add_column :allowed_cidrs, "cidr[]"
    end
  end
end

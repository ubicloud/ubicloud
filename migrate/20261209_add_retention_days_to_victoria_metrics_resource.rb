# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:victoria_metrics_resource) do
      add_column :retention_days, :smallint, null: false, default: 31
      add_constraint(:victoria_metrics_resource_retention_days_check) { retention_days >= 1 }
    end
  end
end

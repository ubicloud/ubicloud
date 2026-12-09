# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:victoria_metrics_resource) do
      set_column_default :retention_days, nil
    end
  end

  down do
    alter_table(:victoria_metrics_resource) do
      set_column_default :retention_days, 31
    end
  end
end

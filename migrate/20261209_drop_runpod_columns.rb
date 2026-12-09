# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:inference_router_target) do
      drop_column :type
      drop_column :config
      drop_column :state
    end

    alter_table(:inference_endpoint) do
      drop_column :external_config
    end

    alter_table(:inference_endpoint_replica) do
      drop_column :external_state
    end
  end

  down do
    alter_table(:inference_endpoint_replica) do
      add_column :external_state, :jsonb, null: false, default: "{}"
    end

    alter_table(:inference_endpoint) do
      add_column :external_config, :jsonb, null: false, default: "{}"
    end

    alter_table(:inference_router_target) do
      add_column :type, String, collate: '"C"', null: false, default: "manual"
      add_column :config, :jsonb, null: false, default: "{}"
      add_column :state, :jsonb, null: false, default: "{}"
    end
  end
end

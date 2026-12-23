# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    alter_table(:postgres_resource) do
      add_index :pool_id, where: Sequel.~(pool_id: nil), name: :postgres_resource_pool_id_idx, concurrently: true
    end
  end
end

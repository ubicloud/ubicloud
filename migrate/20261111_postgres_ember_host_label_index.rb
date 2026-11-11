# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    add_index :postgres_ember, :host_label, unique: true, name: :postgres_ember_host_label_uidx, concurrently: true
  end
end

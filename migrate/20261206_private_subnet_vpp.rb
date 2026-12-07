# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:private_subnet) do
      add_column :vpp, :boolean, null: false, default: false
    end
  end
end

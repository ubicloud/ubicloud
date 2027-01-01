# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:admin_account) do
      add_column :role, :text, collate: '"C"', null: false, default: "admin"
      add_constraint(:admin_account_role_check, role: %w[admin viewer])
    end
  end
end

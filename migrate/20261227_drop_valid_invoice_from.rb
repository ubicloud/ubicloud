# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:billing_info) do
      drop_constraint :valid_invoice_from
    end
  end

  down do
    alter_table(:billing_info) do
      add_constraint :valid_invoice_from, invoice_from: %w[inc bv]
    end
  end
end

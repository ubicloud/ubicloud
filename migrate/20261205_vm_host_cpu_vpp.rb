# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:vm_host_cpu) do
      add_column :vpp, :boolean, null: false, default: false
    end
  end
end

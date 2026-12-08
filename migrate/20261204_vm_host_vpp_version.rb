# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:vm_host) do
      add_column :vpp_version, :text, collate: '"C"'
    end
  end
end

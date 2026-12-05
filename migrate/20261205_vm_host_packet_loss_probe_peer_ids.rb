# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:vm_host) do
      add_column :packet_loss_probe_peer_ids, "uuid[]"
    end
  end
end

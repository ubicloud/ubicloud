# frozen_string_literal: true

require_relative "../../model"

# An ember host that runs a gateway of its own, so a connection to one of its
# embers never leaves the machine. The host routes a slot's address into its
# namespace already, so the on-host gateway dials the ember directly: no proxy
# VM in the path, and no IPsec hop.
#
# The tunnel_* columns are left from the earlier mesh design, where the gateway
# ran on separate VMs and reached hosts over IPsec; an on-host gateway needs
# none of it.
class PostgresGatewayHost < Sequel::Model
  one_to_one :strand, key: :id
  many_to_one :vm_host, key: :id
  many_to_one :postgres_gateway

  plugin ResourceMethods, referencing: UBID::TYPE_VM_HOST, encrypted_columns: :tunnel_keys
  plugin SemaphoreMethods, :reconfigure, :destroy

  dataset_module do
    def ready = exclude(tunnel_pushed_at: nil)
  end
end

# Table: postgres_gateway_host
# Columns:
#  id                  | uuid                     | PRIMARY KEY
#  postgres_gateway_id | uuid                     | NOT NULL
#  tunnel_keys         | text                     |
#  tunnel_rekeyed_at   | timestamp with time zone |
#  tunnel_pushed_at    | timestamp with time zone |
# Indexes:
#  postgres_gateway_host_pkey        | PRIMARY KEY btree (id)
#  postgres_gateway_host_gateway_idx | btree (postgres_gateway_id)
# Foreign key constraints:
#  postgres_gateway_host_id_fkey                  | (id) REFERENCES vm_host(id) ON DELETE CASCADE
#  postgres_gateway_host_postgres_gateway_id_fkey | (postgres_gateway_id) REFERENCES postgres_gateway(id) ON DELETE CASCADE

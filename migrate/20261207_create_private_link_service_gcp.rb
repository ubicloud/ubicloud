# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:private_link_service_gcp_resource) do
      foreign_key :id, :private_link_service, type: :uuid, primary_key: true, on_delete: :cascade
      foreign_key :gcp_vpc_id, :gcp_vpc, type: :uuid, null: false
      column :firewall_priority, :integer
      column :forwarding_rule_ip, :inet
      column :service_attachment_uri, :text, collate: '"C"'
      column :health_check_name, :text, collate: '"C"', null: false
      column :backend_service_name, :text, collate: '"C"', null: false
      column :forwarding_rule_name, :text, collate: '"C"', null: false
      column :private_dns_error, :text, collate: '"C"'

      unique [:gcp_vpc_id, :firewall_priority]
      constraint(:pls_gcp_firewall_priority_range, Sequel.lit("firewall_priority % 2 = 0 AND firewall_priority BETWEEN 9000 AND 9998"))
    end

    create_table(:private_link_service_gcp_nat_subnet) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 474) # UBID.to_base32_n("et") => 474
      foreign_key :private_link_service_gcp_resource_id, :private_link_service_gcp_resource, type: :uuid, null: false, on_delete: :cascade
      foreign_key :gcp_vpc_id, :gcp_vpc, type: :uuid, null: false
      column :cidr, :cidr, null: false
      column :created, :boolean, null: false, default: false
      column :name, :text, collate: '"C"', null: false

      unique [:gcp_vpc_id, :cidr]
      unique [:gcp_vpc_id, :name]
    end

    create_table(:private_link_service_gcp_allowed_endpoint) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 474) # UBID.to_base32_n("et") => 474
      foreign_key :private_link_service_gcp_resource_id, :private_link_service_gcp_resource, type: :uuid, null: false, on_delete: :cascade
      column :position, :integer, null: false
      column :kind, :text, collate: '"C"', null: false
      column :value, :text, collate: '"C"'
      column :psc_connection_id, :text, collate: '"C"'
      column :connection_limit, :integer
      column :description, :text, null: false, default: ""
      column :connected, :boolean, null: false, default: false
      column :status, :text, collate: '"C"'

      unique [:private_link_service_gcp_resource_id, :value], name: :pls_gcp_allowed_endpoint_value_key
      unique [:private_link_service_gcp_resource_id, :psc_connection_id], name: :pls_gcp_allowed_endpoint_psc_connection_id_key
      constraint(:pls_gcp_allowed_endpoint_kind, kind: %w[endpoint project network])
      constraint(:pls_gcp_allowed_endpoint_psc_connection, Sequel.lit("psc_connection_id IS NULL OR kind = 'endpoint'"))
      constraint(:pls_gcp_allowed_endpoint_identified, Sequel.lit("value IS NOT NULL OR psc_connection_id IS NOT NULL"))
      constraint(:pls_gcp_allowed_endpoint_limit, Sequel.lit("connection_limit BETWEEN 1 AND 1000"))
    end
  end
end

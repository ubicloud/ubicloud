# frozen_string_literal: true

require_relative "../model"

class PrivateLinkServiceGcpNatSubnet < Sequel::Model
  many_to_one :private_link_service_gcp_resource, read_only: true

  # The name a new subnet gets. It is stored in the name column when the row
  # is made and read from there afterwards, never derived again.
  def self.name_for(gcp_resource, cidr)
    "#{gcp_resource.name_prefix}-nat-#{cidr.to_s.tr("./", "-")}"
  end
end

# Table: private_link_service_gcp_nat_subnet
# Columns:
#  id                                   | uuid    | PRIMARY KEY DEFAULT gen_random_ubid_uuid(474)
#  private_link_service_gcp_resource_id | uuid    | NOT NULL
#  gcp_vpc_id                           | uuid    | NOT NULL
#  cidr                                 | cidr    | NOT NULL
#  created                              | boolean | NOT NULL DEFAULT false
#  name                                 | text    | NOT NULL
# Indexes:
#  private_link_service_gcp_nat_subnet_pkey                | PRIMARY KEY btree (id)
#  private_link_service_gcp_nat_subnet_gcp_vpc_id_cidr_key | UNIQUE btree (gcp_vpc_id, cidr)
#  private_link_service_gcp_nat_subnet_gcp_vpc_id_name_key | UNIQUE btree (gcp_vpc_id, name)
# Foreign key constraints:
#  private_link_service_gcp_nat__private_link_service_gcp_res_fkey | (private_link_service_gcp_resource_id) REFERENCES private_link_service_gcp_resource(id) ON DELETE CASCADE
#  private_link_service_gcp_nat_subnet_gcp_vpc_id_fkey             | (gcp_vpc_id) REFERENCES gcp_vpc(id)

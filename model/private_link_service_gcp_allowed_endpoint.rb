# frozen_string_literal: true

require_relative "../model"

# A consumer the owner approved: an endpoint, project or VPC network, as its
# kind says. An endpoint approved by PSC connection ID has no value until
# the connection with that ID is found.
class PrivateLinkServiceGcpAllowedEndpoint < Sequel::Model
  many_to_one :private_link_service_gcp_resource, read_only: true

  # The list the owner manages the row in: a key of
  # PrivateLinkServiceGcpResource::CONSUMER_WAYS.
  def way
    psc_connection_id ? "psc_connection" : kind
  end

  def matched?
    !value.nil?
  end
end

# Table: private_link_service_gcp_allowed_endpoint
# Columns:
#  id                                   | uuid    | PRIMARY KEY DEFAULT gen_random_ubid_uuid(474)
#  private_link_service_gcp_resource_id | uuid    | NOT NULL
#  position                             | integer | NOT NULL
#  kind                                 | text    | NOT NULL
#  value                                | text    |
#  psc_connection_id                    | text    |
#  connection_limit                     | integer |
#  description                          | text    | NOT NULL DEFAULT ''::text
#  connected                            | boolean | NOT NULL DEFAULT false
#  status                               | text    |
# Indexes:
#  private_link_service_gcp_allowed_endpoint_pkey | PRIMARY KEY btree (id)
#  pls_gcp_allowed_endpoint_psc_connection_id_key | UNIQUE btree (private_link_service_gcp_resource_id, psc_connection_id)
#  pls_gcp_allowed_endpoint_value_key             | UNIQUE btree (private_link_service_gcp_resource_id, value)
# Check constraints:
#  pls_gcp_allowed_endpoint_identified     | (value IS NOT NULL OR psc_connection_id IS NOT NULL)
#  pls_gcp_allowed_endpoint_kind           | (kind = ANY (ARRAY['endpoint'::text, 'project'::text, 'network'::text]))
#  pls_gcp_allowed_endpoint_limit          | (connection_limit >= 1 AND connection_limit <= 1000)
#  pls_gcp_allowed_endpoint_psc_connection | (psc_connection_id IS NULL OR kind = 'endpoint'::text)
# Foreign key constraints:
#  private_link_service_gcp_allo_private_link_service_gcp_res_fkey | (private_link_service_gcp_resource_id) REFERENCES private_link_service_gcp_resource(id) ON DELETE CASCADE

# frozen_string_literal: true

class Serializers::PrivateLinkService < Serializers::Base
  def self.serialize_internal(pls, options = {}.freeze)
    base = {
      id: pls.ubid,
      name: pls.name,
      location: pls.display_location,
      private_subnet: pls.private_subnet.name,
      state: pls.display_state,
      postgres_resource: pls.postgres_resource&.ubid,
      ports: pls.ports.map { {port: it.port, target_port: it.target_port} },
      allowed_principals: pls.allowed_principals.to_a,
      ip_address_type: pls.ip_address_type,
      private_dns_name: pls.private_dns_name,
      private_hostname: pls.private_hostname,
    }

    if options[:detailed]
      base[:aws] = serialize_aws(pls.private_link_service_aws_resource) if pls.private_link_service_aws_resource
      base[:gcp] = serialize_gcp(pls.private_link_service_gcp_resource) if pls.private_link_service_gcp_resource
    end

    base
  end

  def self.serialize_gcp(gcp)
    {
      service_attachment_uri: gcp.service_attachment_uri,
      forwarding_rule_ip: gcp.forwarding_rule_ip&.to_s,
      nat_cidrs: gcp.nat_subnets.map { it.cidr.to_s },
      private_dns_state: gcp.private_dns_state,
      private_dns_error: gcp.private_dns_error,
      accept_list: gcp.accept_entries.map! { |value, connection_limit| {value:, connection_limit:} },
      approved_endpoints: gcp.approved_endpoints,
      approved_psc_connections: gcp.approved_psc_connections,
      approved_projects: gcp.approved_projects,
      approved_networks: gcp.approved_networks,
    }
  end

  def self.serialize_aws(aws)
    {
      service_name: aws.service_name,
      service_id: aws.service_id,
      supported_regions: aws.supported_regions.to_a,
      allowed_vpc_endpoints: aws.allowed_endpoints.map { {vpc_endpoint_id: it.vpc_endpoint_id, description: it.description} },
      registered_target_ips: aws.registered_target_ips.map(&:to_s),
      private_dns_verification_state: aws.private_dns_verification_state,
    }
  end
end

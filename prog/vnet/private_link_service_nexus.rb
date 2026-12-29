# frozen_string_literal: true

# Creates a service with its ports and provider rows and starts the provider
# nexus on it; holds no labels of its own.
class Prog::Vnet::PrivateLinkServiceNexus < Prog::Base
  subject_is :private_link_service

  DEFAULT_POSTGRES_PORTS = [[5432, 5432], [6432, 6432]].freeze

  def self.assemble(project_id:, private_subnet_id:, name:, allowed_principals:, postgres_resource_id:, ports:, ip_address_type:, aws_supported_regions: [], aws_allowed_vpc_endpoints: [])
    DB.transaction do
      unless (ps = PrivateSubnet[private_subnet_id])
        fail "No existing private subnet"
      end
      location = ps.location
      fail "Private link service must have at least one port" if ports.empty?
      Validation.validate_name(name)
      pg = PostgresResource[postgres_resource_id] if postgres_resource_id

      if location.aws?
        unless (aws_supported_regions - PrivateLinkServiceAwsResource::SUPPORTED_REGIONS).empty?
          fail "Unsupported AWS region for cross-region access"
        end
        private_dns_name = PrivateLinkService.default_private_dns_name(pg)
      elsif location.gcp?
        validate_gcp(ps, pg, ports)
        ip_address_type = "dual"
        # Only v3 hostnames have a private domain apart from the public names.
        private_dns_name = PrivateLinkService.default_private_dns_name(pg) if pg.hostname_version == "v3"
      else
        fail "Private link services are only supported on AWS and GCP"
      end

      pls = PrivateLinkService.create(
        project_id:,
        location_id: ps.location_id,
        private_subnet_id: ps.id,
        postgres_resource_id:,
        name:,
        allowed_principals: Sequel.pg_array(allowed_principals, :text),
        private_dns_name:,
        ip_address_type:,
      )
      # One INSERT for all ports.
      port_ids = PrivateLinkServicePort.import(
        [:private_link_service_id, :port, :target_port],
        ports.map { |port, target_port| [pls.id, port, target_port] },
        return: :primary_key,
      )

      prog = if location.aws?
        aws = PrivateLinkServiceAwsResource.create_with_id(pls, supported_regions: Sequel.pg_array((aws_supported_regions - [location.name]).uniq.sort, :text))
        unless aws_allowed_vpc_endpoints.empty?
          PrivateLinkServiceAwsAllowedEndpoint.multi_insert(aws_allowed_vpc_endpoints.map { |vpc_endpoint_id, description| {private_link_service_aws_resource_id: aws.id, vpc_endpoint_id:, description:} })
        end
        PrivateLinkServicePortAwsResource.import([:id], port_ids.zip)
        "Vnet::Aws::PrivateLinkServiceNexus"
      else
        PrivateLinkServiceGcpResource.create_with_id(pls, gcp_vpc_id: ps.gcp_vpc.id, **PrivateLinkServiceGcpResource.initial_names(pls.ubid))
        "Vnet::Gcp::PrivateLinkServiceNexus"
      end

      Strand.create_with_id(pls, prog:, label: "start")
    end
  end

  def self.validate_gcp(ps, pg, ports)
    fail Validation::ValidationFailed.new("postgres_resource_id" => "A GCP service needs a PostgreSQL resource") unless pg
    unless pg.use_separate_management_nic? && pg.servers.all? { it.vm.management_nic }
      fail Validation::ValidationFailed.new("postgres_resource_id" => "The PostgreSQL resource must use dual-NIC servers")
    end
    unless ports.all? { |port, target_port| port == target_port }
      fail Validation::ValidationFailed.new("ports" => "GCP does not remap ports: port and target port must be equal")
    end
    allowed = PrivateLinkServiceGcpResource.allowed_ports(pg.project)
    unless (refused = ports.map(&:last) - allowed).empty?
      fail Validation::ValidationFailed.new("ports" => "Port #{refused.join(", ")} cannot be exposed; this project may expose: #{allowed.empty? ? "none" : allowed.join(", ")}")
    end
    # Keyed to the resource: a GCP service is created from it, not from a subnet.
    fail Validation::ValidationFailed.new("postgres_resource_id" => "The private subnet of the PostgreSQL resource has no GCP VPC yet") unless ps.gcp_vpc
  end
end

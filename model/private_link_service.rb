# frozen_string_literal: true

require_relative "../model"

# The subnet is fixed at creation: project_id and location_id are pinned to
# the subnet's by a composite foreign key, and the name is unique per project
# and location. Provider state lives on PrivateLinkServiceAwsResource.
class PrivateLinkService < Sequel::Model
  one_to_one :strand, key: :id
  many_to_one :project
  many_to_one :location, read_only: true
  many_to_one :private_subnet, read_only: true
  many_to_one :postgres_resource, read_only: true
  one_to_many :ports, class: :PrivateLinkServicePort, order: :port, read_only: true
  one_to_one :private_link_service_aws_resource, key: :id, read_only: true
  one_to_one :private_link_service_gcp_resource, key: :id, read_only: true

  plugin :association_dependencies, ports: :destroy, private_link_service_aws_resource: :destroy, private_link_service_gcp_resource: :destroy
  plugin ResourceMethods
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :destroy, :reconcile, :update_permissions, :reconcile_connections
  dataset_module Pagination

  def display_location
    location.display_name
  end

  def before_update
    if (changed_columns & [:private_subnet_id, :project_id, :location_id]).any?
      fail "A private link service cannot move to another private subnet"
    end
    super
  end

  def path
    "/location/#{display_location}/private-link-service/#{name}"
  end

  # The provider nexus classifies its own labels.
  def display_state
    return "deleting" if destroy_set? || strand.nil?

    prog = Object.const_get("Prog::#{strand.prog}")
    return "deleting" if prog::DESTROY_LABELS.include?(strand.label)
    return "available" if prog::BACKGROUND_LABELS.include?(strand.label)

    "creating"
  end

  # The attached resource's current primary; empty without one.
  def target_vms
    [postgres_resource&.representative_server&.vm].compact
  end

  def target_ip_address_type
    (ip_address_type == "ipv6") ? "ipv6" : "ipv4"
  end

  def target_ip(vm)
    (target_ip_address_type == "ipv6") ? vm.ip6 : vm.private_ipv4
  end

  def update_allowed_principals(principals)
    update(allowed_principals: Sequel.pg_array(principals.map(&:strip).uniq, :text))
    incr_update_permissions
  end

  # The domain AWS verifies: a wildcard name (*.example.com) is verified at
  # example.com.
  def private_dns_domain
    private_dns_name&.delete_prefix("*.")
  end

  def self.served_dns_zone_ids
    DB[:dns_servers_dns_zones].join(:dns_servers_vms, dns_server_id: :dns_server_id).select(:dns_zone_id)
  end

  def self.dns_zone_served?(zone)
    !served_dns_zone_ids.where(dns_zone_id: zone.id).empty?
  end

  # Longest match wins; served_only: false also finds a zone that lost its servers.
  def self.managed_dns_zone_for(domain, served_only: true)
    return unless domain

    labels = domain.split(".")
    candidates = labels.each_index.map { labels[it..].join(".") }
    zones = DnsZone.where(name: candidates)
    zones = zones.where(id: served_dns_zone_ids) if served_only
    zones.reverse(Sequel.function(:length, :name)).first
  end

  def managed_private_dns_zone
    PrivateLinkService.managed_dns_zone_for(private_dns_domain)
  end

  # The private SAN of the resource's certificate (a wildcard under v3, the
  # private hostname under v2), so a consumer resolving the resource's private
  # hostname through the endpoint passes verify-full. v1 names carry no ubid.
  def self.default_private_dns_name(pg)
    return unless pg && pg.hostname_version != "v1" && (zone = pg.dns_zone) && dns_zone_served?(zone)

    pg.cert_private_hostname
  end

  # A resource without a DNS zone answers with its primary's address, so
  # nothing until that primary exists.
  def private_hostname
    return unless (pg = postgres_resource)

    pg.private_hostname if pg.dns_zone || pg.representative_server
  end

  # The row lock serializes concurrent attaches.
  def attach_postgres_resource(pg)
    DB.transaction do
      lock!
      if postgres_resource_id
        fail Validation::ValidationFailed.new("postgres_resource_id" => "A PostgreSQL resource is already attached")
      end
      unless pg.private_link_service_dataset.empty?
        fail Validation::ValidationFailed.new("postgres_resource_id" => "PostgreSQL resource already has a private link service")
      end

      update(postgres_resource_id: pg.id, private_dns_name: PrivateLinkService.default_private_dns_name(pg))
      forget_private_dns_verification
      incr_reconcile
    end
  end
end

# Table: private_link_service
# Columns:
#  id                   | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(725)
#  created_at           | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  project_id           | uuid                     | NOT NULL
#  location_id          | uuid                     | NOT NULL
#  private_subnet_id    | uuid                     | NOT NULL
#  postgres_resource_id | uuid                     |
#  name                 | text                     | NOT NULL
#  allowed_principals   | text[]                   | NOT NULL DEFAULT '{}'::text[]
#  private_dns_name     | text                     |
#  ip_address_type      | text                     | NOT NULL DEFAULT 'ipv4'::text
# Indexes:
#  private_link_service_pkey                            | PRIMARY KEY btree (id)
#  private_link_service_postgres_resource_id_key        | UNIQUE btree (postgres_resource_id)
#  private_link_service_project_id_location_id_name_key | UNIQUE btree (project_id, location_id, name)
# Check constraints:
#  private_link_service_ip_address_type_check | (ip_address_type = ANY (ARRAY['ipv4'::text, 'ipv6'::text, 'dual'::text]))
# Foreign key constraints:
#  private_link_service_postgres_resource_fkey | (postgres_resource_id, private_subnet_id) REFERENCES postgres_resource(id, private_subnet_id)
#  private_link_service_private_subnet_fkey    | (private_subnet_id, project_id, location_id) REFERENCES private_subnet(id, project_id, location_id)
# Referenced By:
#  private_link_service_aws_resource | private_link_service_aws_resource_id_fkey              | (id) REFERENCES private_link_service(id) ON DELETE CASCADE
#  private_link_service_gcp_resource | private_link_service_gcp_resource_id_fkey              | (id) REFERENCES private_link_service(id) ON DELETE CASCADE
#  private_link_service_port         | private_link_service_port_private_link_service_id_fkey | (private_link_service_id) REFERENCES private_link_service(id) ON DELETE CASCADE

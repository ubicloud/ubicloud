# frozen_string_literal: true

require_relative "../model"

class VictoriaMetricsResource < Sequel::Model
  one_to_one :strand, key: :id
  many_to_one :project
  many_to_one :location, read_only: true
  one_to_many :servers, class: :VictoriaMetricsServer, is_used: true
  one_to_one :representative_server, class: :VictoriaMetricsServer, conditions: {is_representative: true}, read_only: true
  many_to_one :private_subnet, read_only: true

  plugin ResourceMethods, redacted_columns: [:root_cert_1, :root_cert_2],
    encrypted_columns: [:admin_password, :root_cert_key_1, :root_cert_key_2]
  plugin SemaphoreMethods, :destroy, :reconfigure, :refresh_dns_record

  def self.client_for_project(prj_id)
    if Config.victoria_metrics_endpoint_override
      return VictoriaMetrics::Client.new(endpoint: Config.victoria_metrics_endpoint_override)
    end
    vmr = nil
    [prj_id, Config.victoria_metrics_service_project_id].each do |project_id|
      next unless project_id
      break if (vmr = VictoriaMetricsResource.first(project_id:))
    end

    dev_client = VictoriaMetrics::Client.new(endpoint: "http://localhost:8428") if Config.development?
    return dev_client unless vmr

    client = vmr.representative_server&.client || dev_client

    secondary = vmr.servers_dataset.where(is_representative: false).first
    return client if secondary.nil?

    VictoriaMetrics::TeeClient.new(primary: client, secondaries: [secondary.client])
  end

  def hostname
    "#{name}.#{Config.victoria_metrics_host_name}"
  end

  def dns_zone
    @dns_zone ||= DnsZone.first(project_id: Config.victoria_metrics_service_project_id, name: Config.victoria_metrics_host_name)
  end

  # Returns array of any DNS record lookup failures
  def check_all_dns_records
    return [].freeze unless dns_zone && (vm = representative_server&.vm)

    record_name = hostname
    nameservers = dns_zone.dns_servers(eager: :vms).flat_map { it.vms.map(&:ip4_string) }

    DnsChecker.open(nameservers) do |dns|
      dns.check(:A, record_name, vm.ip4_string)
      dns.check(:AAAA, record_name, vm.ip6_string)
    end
  end

  def root_certs
    [root_cert_1, root_cert_2].join("\n") if root_cert_1 && root_cert_2
  end

  def set_firewall_rules
    private_subnet.firewalls.first.replace_firewall_rules(
      Config.control_plane_outbound_cidrs.map { {cidr: it, port_range: Sequel.pg_range(22..22)} } + [
        {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(8427..8427)},
        {cidr: "::/0", port_range: Sequel.pg_range(8427..8427)},
      ],
    )
  end
end

# Table: victoria_metrics_resource
# Columns:
#  id                          | uuid                     | PRIMARY KEY
#  name                        | text                     | NOT NULL
#  created_at                  | timestamp with time zone | NOT NULL DEFAULT now()
#  admin_user                  | text                     | NOT NULL
#  admin_password              | text                     | NOT NULL
#  target_vm_size              | text                     | NOT NULL
#  target_storage_size_gib     | bigint                   | NOT NULL
#  root_cert_1                 | text                     |
#  root_cert_key_1             | text                     |
#  root_cert_2                 | text                     |
#  root_cert_key_2             | text                     |
#  certificate_last_checked_at | timestamp with time zone | NOT NULL DEFAULT now()
#  project_id                  | uuid                     | NOT NULL
#  location_id                 | uuid                     | NOT NULL
#  private_subnet_id           | uuid                     |
#  retention_days              | smallint                 | NOT NULL DEFAULT 31
# Indexes:
#  victoria_metrics_resource_pkey | PRIMARY KEY btree (id)
# Check constraints:
#  victoria_metrics_resource_retention_days_check | (retention_days >= 1)
# Foreign key constraints:
#  victoria_metrics_resource_location_id_fkey       | (location_id) REFERENCES location(id)
#  victoria_metrics_resource_private_subnet_id_fkey | (private_subnet_id) REFERENCES private_subnet(id)
#  victoria_metrics_resource_project_id_fkey        | (project_id) REFERENCES project(id)
# Referenced By:
#  victoria_metrics_server | victoria_metrics_server_victoria_metrics_resource_id_fkey | (victoria_metrics_resource_id) REFERENCES victoria_metrics_resource(id)

# frozen_string_literal: true

require_relative "../model"

class PrivateSubnet < Sequel::Model
  many_to_one :project
  many_to_many :vms, join_table: :nic, read_only: true
  one_to_many :nics, read_only: true
  one_to_one :strand, key: :id
  many_to_many :firewalls, remover: nil
  one_to_many :load_balancers, read_only: true
  one_to_many :private_link_services, read_only: true
  one_to_many :vpc_peerings, read_only: true, order: [:created_at, :id]
  many_to_one :location
  one_to_one :private_subnet_aws_resource, key: :id, read_only: true
  one_through_one :gcp_vpc, join_table: :private_subnet_gcp_vpc, read_only: true

  PRIVATE_24_BLOCK_COUNT = 2**16 + 2**12 + 2**8
  PRIVATE_SUBNET_RANGES = [
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
  ].to_h {
    prefix = Integer(it.split("/").last, 10)
    [it, [prefix, PRIVATE_24_BLOCK_COUNT - 2**prefix].freeze]
  }.freeze

  PRIVATE_IPV4_NETS = PRIVATE_SUBNET_RANGES.keys.map { NetAddr::IPv4Net.parse(it) }.freeze

  BANNED_IPV4_SUBNETS = [
    NetAddr::IPv4Net.parse("172.16.0.0/16"),
    NetAddr::IPv4Net.parse("172.17.0.0/16"),
    NetAddr::IPv4Net.parse("172.18.0.0/16"),
    NetAddr::IPv4Net.parse("172.31.0.0/16"),
  ].freeze

  DEFAULT_AWS_SUBNET_PREFIX_LEN = 16
  DEFAULT_SUBNET_PREFIX_LEN = 26

  GCP_MANAGEMENT_SUBNET_NAME = "ubicloud-pg-mgmt"
  GCP_GITHUB_RUNNER_SUBNET_NAME = "ubicloud-github-runners"

  dataset_module Pagination

  dataset_module do
    def overlapping_net4(net)
      where(Sequel.pg_inet_op(:net4).contains_or_contained_by(net.to_s))
    end
  end

  include ObjectTag::Cleanup

  def connected_subnets
    PrivateSubnet
      .where(id: DB[:connected_subnet].where(id => [:subnet_id_1, :subnet_id_2]).select(Sequel.case({id => :subnet_id_2}, :subnet_id_1, :subnet_id_1)))
      .all
  end

  def attached_vms
    vms_dataset
      .association_join(:strand)
      .exclude(label: "destroy")
      .exclude(Sequel[:vm][:id] => Semaphore
        .where(
          strand_id: nics_dataset.select(:vm_id),
          name: "destroy",
        )
        .select(:strand_id))
  end

  def all_nics
    nics + connected_subnets.flat_map(&:nics)
  end

  # True when the subnet has a dedicated mgmt security group, distinct from
  # the user group, that carries the control plane SSH ingress rules. Legacy
  # subnets record the shared group in both columns until the NIC migration
  # splits them.
  def dedicated_mgmt_security_group?
    ps_aws = private_subnet_aws_resource
    !ps_aws.mgmt_security_group_id.nil? && ps_aws.mgmt_security_group_id != ps_aws.user_security_group_id
  end

  def self.gcp_management_subnet(location)
    first(project_id: Config.postgres_service_project_id, location_id: location.id, name: GCP_MANAGEMENT_SUBNET_NAME)
  end

  def gcp_management?
    name == GCP_MANAGEMENT_SUBNET_NAME && project_id == Config.postgres_service_project_id
  end

  def gcp_github_runner?
    name == GCP_GITHUB_RUNNER_SUBNET_NAME && project_id == Config.github_runner_service_project_id
  end

  def dedicated_gcp_vpc?
    vpc = gcp_vpc
    !vpc.nil? && vpc.dedicated_for_subnet_id == id && !vpc.is_management
  end

  def before_destroy
    PrivateSubnetFirewall.where(private_subnet_id: id).destroy
    super
  end

  def display_location
    location.display_name
  end

  def path
    "/location/#{display_location}/private-subnet/#{name}"
  end

  plugin ResourceMethods
  plugin ProviderDispatcher, __FILE__

  def self.ubid_to_name(ubid)
    ubid.to_s[0..7]
  end

  # The values that display_state can return. The enum of PrivateSubnet.state
  # in openapi.yml must list the same ones.
  DISPLAY_STATES = %w[creating available refreshing_keys deleting].freeze

  def display_state
    return "deleting" if destroying_set? || destroy_set?
    (state == "waiting") ? "available" : state
  end

  plugin SemaphoreMethods, :destroy, :refresh_keys, :add_new_nic, :update_firewall_rules, :migrate,
    :nic_phase_done

  def self.random_subnet(cidr_size)
    subnets = PRIVATE_SUBNET_RANGES.select { |_, (prefix, _)|
      prefix < cidr_size
    }

    raise "No subnet found for cidr size #{cidr_size}" if subnets.empty?

    subnets.max_by { |_, (_, weight)| rand**(1.0 / weight) }.first
  end

  # Pick a random address inside this subnet's IPv4 range, skipping the
  # addresses the underlying provider reserves. The exact reservation count
  # is dispatched through the provider (see #ipv4_reservation) so that each
  # provider contributes only the addresses it actually reserves instead of
  # the union of every provider's constraints.
  def random_private_ipv4
    cidr_size = nic_ipv4_prefix_len || [32, (net4.netmask.prefix_len + 8)].min
    block_size = 2**(32 - cidr_size)

    # Skip the blocks that overlap the addresses the provider reserves at the
    # edges of the subnet, e.g. the first /24 of a /16 parent contains the
    # reserved gateway/DNS addresses and must not be leased to a VM.
    leading, trailing = ipv4_reservation.map { (it + block_size - 1) / block_size }
    free_blocks = 2**(cidr_size - net4.netmask.prefix_len) - leading - trailing
    fail "#{net4} has no /#{cidr_size} block outside the reserved addresses" unless free_blocks > 0

    # A block must not overlap an existing NIC's block of any size, so a /32
    # never lands inside the pod range of a Kubernetes node. NetAddr#rel is
    # nil only for unrelated blocks.
    taken = nics.filter_map(&:private_ipv4)

    Prog::Vnet::SubnetNexus.until_random_ip("Could not find random IPv4 after 1000 iterations") do
      addr = net4.nth_subnet(cidr_size, SecureRandom.random_number(free_blocks) + leading)
      addr unless taken.any? { it.rel(addr) }
    end
  end

  def random_host_ipv4
    Prog::Vnet::SubnetNexus.until_random_ip("Could not find random IPv4 after 1000 iterations") { _random_host_ipv4 }
  end

  private def _random_host_ipv4
    leading, trailing = ipv4_reservation
    addr = net4.nth(SecureRandom.random_number(net4.len - leading - trailing) + leading)
    host = NetAddr::IPv4Net.new(addr, NetAddr::Mask32.new(32))
    host if nics_dataset.where(private_ipv4: host.to_s).empty?
  end

  def random_private_ipv6
    addr = net6.nth_subnet(79, SecureRandom.random_number(2**(79 - net6.netmask.prefix_len) - 2).to_i + 1)
    return random_private_ipv6 if nics.any? { |nic| nic.private_ipv6.to_s == addr.to_s }

    addr
  end

  def incr_destroy_if_only_used_internally(ubid:, vm_ids:)
    firewalls_dataset = self.firewalls_dataset

    # Destroy customer firewall if it isn't used in other private subnets
    # and hasn't been renamed.
    firewalls_dataset
      .where(name: "#{ubid}-firewall")
      .exclude(id: DB[:firewalls_private_subnets].select(:firewall_id).exclude(private_subnet_id: id))
      .destroy

    # Destroy private subnet if it hasn't been renamed and it has no other VMs or firewalls
    remaining_nics = nics_dataset
      .exclude(vm_id: vm_ids)
      .exclude(vm_id: nil)
      .exclude(vm_id: Semaphore.where(name: ["destroy", "destroying"]).select(:strand_id))
    if name == "#{ubid}-subnet" && remaining_nics.empty? && firewalls_dataset.empty?
      incr_destroy
    end
  end

  private

  def subnet_hash(subnet)
    small_id_ps, large_id_ps = [self, subnet].sort_by(&:id)
    {subnet_id_1: small_id_ps.id, subnet_id_2: large_id_ps.id}
  end
end

# Table: private_subnet
# Columns:
#  id                  | uuid                     | PRIMARY KEY
#  net6                | cidr                     | NOT NULL
#  net4                | cidr                     | NOT NULL
#  state               | text                     | NOT NULL DEFAULT 'creating'::text
#  name                | text                     | NOT NULL
#  last_rekey_at       | timestamp with time zone | NOT NULL DEFAULT now()
#  project_id          | uuid                     | NOT NULL
#  location_id         | uuid                     | NOT NULL
#  firewall_priority   | integer                  |
#  nic_ipv4_prefix_len | integer                  |
# Indexes:
#  vm_private_subnet_pkey                                | PRIMARY KEY btree (id)
#  private_subnet_id_project_id_location_id_uidx         | UNIQUE btree (id, project_id, location_id)
#  private_subnet_project_id_location_id_name_uidx       | UNIQUE btree (project_id, location_id, name)
#  private_subnet_project_location_firewall_priority_idx | UNIQUE btree (project_id, location_id, firewall_priority) WHERE firewall_priority IS NOT NULL
#  private_subnet_location_id_private_idx                | btree (location_id) WHERE location_id <> ALL (ARRAY['caa7a807-36c5-8420-a75c-f906839dad71'::uuid, '1f214853-0bc4-8020-b910-dffb867ef44f'::uuid, '6b9ef786-b842-8420-8c65-c25e3d4bdf3d'::uuid, 'e0865080-9a3d-8020-a812-f5817c7afe7f'::uuid])
# Check constraints:
#  private_subnet_firewall_priority_check   | (firewall_priority IS NULL OR firewall_priority >= 1000 AND firewall_priority <= 8998 AND (firewall_priority % 2) = 0)
#  private_subnet_nic_ipv4_prefix_len_check | (nic_ipv4_prefix_len IS NULL OR nic_ipv4_prefix_len > masklen(net4::inet) AND nic_ipv4_prefix_len <= 32)
# Foreign key constraints:
#  private_subnet_location_id_fkey | (location_id) REFERENCES location(id)
#  private_subnet_project_id_fkey  | (project_id) REFERENCES project(id)
# Referenced By:
#  connected_subnet                   | connected_subnet_subnet_id_1_fkey                         | (subnet_id_1) REFERENCES private_subnet(id)
#  connected_subnet                   | connected_subnet_subnet_id_2_fkey                         | (subnet_id_2) REFERENCES private_subnet(id)
#  firewalls_private_subnets          | firewalls_private_subnets_private_subnet_id_fkey          | (private_subnet_id) REFERENCES private_subnet(id)
#  gcp_vpc                            | gcp_vpc_dedicated_for_subnet_id_fkey                      | (dedicated_for_subnet_id) REFERENCES private_subnet(id)
#  github_installation_private_subnet | github_installation_private_subnet_private_subnet_id_fkey | (private_subnet_id) REFERENCES private_subnet(id) ON DELETE CASCADE
#  inference_endpoint                 | inference_endpoint_private_subnet_id_fkey                 | (private_subnet_id) REFERENCES private_subnet(id)
#  inference_router                   | inference_router_private_subnet_id_fkey                   | (private_subnet_id) REFERENCES private_subnet(id)
#  kubernetes_cluster                 | kubernetes_cluster_private_subnet_id_fkey                 | (private_subnet_id) REFERENCES private_subnet(id)
#  load_balancer                      | load_balancer_private_subnet_id_fkey                      | (private_subnet_id) REFERENCES private_subnet(id)
#  minio_cluster                      | minio_cluster_private_subnet_id_fkey                      | (private_subnet_id) REFERENCES private_subnet(id)
#  nic                                | nic_private_subnet_id_fkey                                | (private_subnet_id) REFERENCES private_subnet(id)
#  nic                                | nic_rekey_coordinator_id_fkey                             | (rekey_coordinator_id) REFERENCES private_subnet(id)
#  parseable_resource                 | parseable_resource_private_subnet_id_fkey                 | (private_subnet_id) REFERENCES private_subnet(id)
#  postgres_resource                  | postgres_resource_private_subnet_id_fkey                  | (private_subnet_id) REFERENCES private_subnet(id)
#  private_link_service               | private_link_service_private_subnet_fkey                  | (private_subnet_id, project_id, location_id) REFERENCES private_subnet(id, project_id, location_id)
#  private_subnet_aws_resource        | private_subnet_aws_resource_id_fkey                       | (id) REFERENCES private_subnet(id)
#  private_subnet_gcp_vpc             | private_subnet_gcp_vpc_private_subnet_id_fkey             | (private_subnet_id) REFERENCES private_subnet(id) ON DELETE CASCADE
#  victoria_metrics_resource          | victoria_metrics_resource_private_subnet_id_fkey          | (private_subnet_id) REFERENCES private_subnet(id)
#  vpc_peering                        | vpc_peering_private_subnet_id_fkey                        | (private_subnet_id) REFERENCES private_subnet(id)

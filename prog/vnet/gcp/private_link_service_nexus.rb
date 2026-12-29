# frozen_string_literal: true

require "google/cloud/compute/v1"

# PoC. Every ensure_* label is idempotent; the chain re-runs on reconcile.
class Prog::Vnet::Gcp::PrivateLinkServiceNexus < Prog::Base
  include GcpLro
  include GcpFirewallPolicy

  subject_is :private_link_service, :private_link_service_gcp_resource

  V1 = Google::Cloud::Compute::V1

  BACKGROUND_LABELS = %w[wait reconcile_connections].freeze
  DESTROY_LABELS = %w[
    destroy delete_service_attachment wait_service_attachment_deleted delete_forwarding_rule wait_forwarding_rule_deleted
    delete_backend_service wait_backend_service_deleted delete_negs wait_neg_deleted remove_guest_routes
    delete_health_check wait_health_check_deleted delete_firewall_rules delete_psc_subnets wait_psc_subnet_deleted
  ].freeze

  # Shared address space (RFC 6598), below the default Postgres management
  # range (Config.gcp_postgres_mgmt_net4, 100.64.32.0/19).
  PSC_NAT_POOL = "100.64.0.0/19"
  PSC_NAT_PREFIX = 25
  HEALTH_CHECK_RANGES = ["35.191.0.0/16", "130.211.0.0/22"].freeze
  HEALTH_CHECK_PORT = 5432
  FIREWALL_PRIORITIES = (9000..9998).step(2)
  REFRESH_SECONDS = 5 * 60
  NETPLAN_PATH = "/etc/netplan/62-ubicloud-psc.yaml"

  def transaction_around_run?
    false
  end

  def gcp
    private_link_service_gcp_resource
  end

  def credential
    @credential ||= gcp.credential
  end

  def gcp_project_id
    @gcp_project_id ||= gcp.gcp_project_id
  end

  def gcp_region
    @gcp_region ||= gcp.gcp_region
  end

  def firewall_policy_name
    gcp.gcp_vpc.name
  end

  def gce_name(suffix)
    "#{gcp.backend_service_name.delete_suffix("-bs")}-#{suffix}"
  end

  def project_path
    "projects/#{gcp_project_id}"
  end

  def region_path
    "#{project_path}/regions/#{gcp_region}"
  end

  def network_url
    "#{project_path}/global/networks/#{gcp.gcp_vpc.name}"
  end

  def subnet_url
    "#{region_path}/subnetworks/ubicloud-#{private_link_service.private_subnet.ubid}"
  end

  def zones
    @zones ||= private_link_service.location.azs.map { "#{gcp_region}-#{it.az}" }.sort!
  end

  # The servers that carry the guest route: all but the standbys that are
  # being replaced or destroyed. The primary always does, whatever its
  # state, since it is the target.
  def routed_server_vms
    servers = private_link_service.postgres_resource&.servers || [].freeze
    servers.reject { !it.is_representative && (it.needs_recycling? || it.destroy_set?) }.map!(&:vm)
  end

  def vm_zone(vm)
    "#{gcp_region}-#{vm.vm_gcp_resource.location_az.az}"
  end

  def gone?
    yield
    false
  rescue Google::Cloud::NotFoundError
    true
  end

  # What a wait_* label does with an operation that failed: log it and run
  # the label that started it again later.
  def retry_failed_op(name, op, label)
    clear_gcp_op(name)
    Clog.emit("private link service GCP operation failed", {private_link_service_gcp_op_failed: {ubid: private_link_service.ubid, operation: name, error: op_error_message(op)}})
    nap_hop(15, label)
  end

  label def start
    register_deadline("wait", 20 * 60, message: "finish setup")
    nap 10 unless private_link_service.private_subnet.strand.label == "wait"
    hop_ensure_psc_subnet
  end

  label def ensure_psc_subnet
    unless (pending = gcp.nat_subnets_dataset.first(created: false))
      hop_allocate_psc_subnet if gcp.nat_subnets_dataset.empty?
      hop_ensure_firewall_rules
    end

    begin
      op = credential.subnetworks_client.insert(
        project: gcp_project_id,
        region: gcp_region,
        subnetwork_resource: V1::Subnetwork.new(
          name: pending.name,
          description: "PSC NAT subnet of #{private_link_service.ubid}",
          ip_cidr_range: pending.cidr.to_s,
          network: network_url,
          purpose: "PRIVATE_SERVICE_CONNECT",
          stack_type: "IPV4_ONLY",
        ),
      )
    rescue Google::Cloud::AlreadyExistsError
      # Left by a run that stopped after the insert.
      Clog.emit("private link service PSC NAT subnet created", {private_link_service_nat_subnet: {ubid: private_link_service.ubid, cidr: pending.cidr.to_s}})
      start_transaction do
        pending.update(created: true)
        hop_ensure_firewall_rules
      end
    end

    save_gcp_op("psc_subnet", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_psc_subnet
  end

  # GCP accepts the insert of a range it cannot use, one that overlaps
  # another subnet for example, and fails the operation with INVALID_USAGE
  # and "Invalid IPCidrRange: ...". That range is given up for the next
  # one. Any other failure needs a person.
  label def wait_psc_subnet
    pending = gcp.nat_subnets_dataset.first(created: false)
    poll_and_clear_gcp_op("psc_subnet") do |op|
      message = op_error_message(op)
      unless op_error_code(op) == "INVALID_USAGE" && message.include?("Invalid IPCidrRange")
        raise "GCP subnet #{pending.name} creation failed: #{message}"
      end

      Clog.emit("private link service PSC NAT subnet range refused", {private_link_service_nat_conflict: {ubid: private_link_service.ubid, cidr: pending.cidr.to_s, error: message}})
      clear_gcp_op("psc_subnet")
      strand.stack.first["psc_cidr_conflicts"] = (frame["psc_cidr_conflicts"] || [].freeze) + [pending.cidr.to_s]
      strand.modified!(:stack)
      start_transaction do
        pending.destroy
        hop_ensure_psc_subnet
      end
    end

    Clog.emit("private link service PSC NAT subnet created", {private_link_service_nat_subnet: {ubid: private_link_service.ubid, cidr: pending.cidr.to_s}})
    start_transaction do
      pending.update(created: true)
      hop_ensure_firewall_rules
    end
  end

  label def allocate_psc_subnet
    pool = NetAddr::IPv4Net.parse(PSC_NAT_POOL)
    taken = PrivateLinkServiceGcpNatSubnet.where(gcp_vpc_id: gcp.gcp_vpc_id).select_map(:cidr).map!(&:to_s) + (frame["psc_cidr_conflicts"] || [].freeze)
    existing = credential.subnetworks_client.list(project: gcp_project_id, region: gcp_region)
      .select { it.network.end_with?("/networks/#{gcp.gcp_vpc.name}") && !it.ip_cidr_range.empty? }
      .map! { NetAddr::IPv4Net.parse(it.ip_cidr_range) }
    # The servers' management NIC sits in this range in another VPC, so a
    # NAT subnet there would mix consumer and management addresses.
    existing << NetAddr::IPv4Net.parse(Config.gcp_postgres_mgmt_net4)
    candidate = (0...pool.subnet_count(PSC_NAT_PREFIX)).lazy.map { pool.nth_subnet(PSC_NAT_PREFIX, it) }
      .find { |net| !taken.include?(net.to_s) && existing.none? { net.rel(it) } }
    fail "No free PSC NAT subnet in #{PSC_NAT_POOL} for #{private_link_service.ubid}" unless candidate

    start_transaction do
      PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp.gcp_vpc_id, cidr: candidate.to_s, name: PrivateLinkServiceGcpNatSubnet.name_for(gcp, candidate))
      hop_ensure_psc_subnet
    end
  end

  label def ensure_firewall_rules
    unless gcp.firewall_priority
      used = PrivateLinkServiceGcpResource.where(gcp_vpc_id: gcp.gcp_vpc_id).exclude(firewall_priority: nil).select_map(:firewall_priority)
      slot = FIREWALL_PRIORITIES.find { !used.include?(it) } || fail("No free firewall priority for #{private_link_service.ubid}")
      # Recorded before the rules are made, so that destroy finds them.
      start_transaction do
        gcp.update(firewall_priority: slot)
        hop_ensure_firewall_rules
      end
    end

    # Only the ports the project allows are opened. They were checked when
    # the service was created; this covers a list changed since.
    ports = gcp.exposed_ports.map!(&:to_s)
    refused = private_link_service.ports.map { it.target_port.to_s } - ports
    unless refused.empty?
      Clog.emit("private link service ports not allowed", {private_link_service_ports_refused: {ubid: private_link_service.ubid, refused:, exposed: ports}})
    end
    if ports.empty?
      # A rule without ports would allow them all, so the rules go instead.
      remove_firewall_policy_rule(gcp.firewall_priority)
      remove_firewall_policy_rule(gcp.firewall_priority + 1)
      nap 5 * 60
    end
    dest_ip_ranges = [private_link_service.private_subnet.net4.to_s]
    # Every VM in the subnet is bound to the subnet's secure tag
    # (Prog::Vnet::Gcp::UpdateFirewallRules.desired_tag_values), so the rules
    # target that tag like the subnet's own rules. Firewall rules name the
    # tagValues/<id> form, which is resolved from the namespaced name.
    subnet_tag = credential.crm_client.get_tag_value_namespaced(
      name: "#{gcp_project_id}/ubicloud-subnet-#{private_link_service.private_subnet.ubid}/#{GcpFirewallPolicy::TAG_VALUE}",
    )
    target_secure_tags = [subnet_tag.name]
    ensure_firewall_policy_rule(
      priority: gcp.firewall_priority,
      direction: "INGRESS",
      action: "allow",
      src_ip_ranges: HEALTH_CHECK_RANGES,
      dest_ip_ranges:,
      layer4_configs: [{ip_protocol: "tcp", ports: [HEALTH_CHECK_PORT.to_s]}],
      target_secure_tags:,
      description: "To allow PSC traffic: load balancer health checks for #{private_link_service.ubid}",
    )
    # The forwarding rule takes all ports, so this rule is the only port filter.
    ensure_firewall_policy_rule(
      priority: gcp.firewall_priority + 1,
      direction: "INGRESS",
      action: "allow",
      src_ip_ranges: gcp.nat_subnets.select(&:created).map! { it.cidr.to_s },
      dest_ip_ranges:,
      layer4_configs: [{ip_protocol: "tcp", ports:}],
      target_secure_tags:,
      description: "To allow PSC traffic: consumer connections for #{private_link_service.ubid}",
    )
    hop_ensure_health_check
  end

  # An existing check on another port is updated.
  label def ensure_health_check
    client = credential.region_health_checks_client
    existing = begin
      client.get(project: gcp_project_id, region: gcp_region, health_check: gcp.health_check_name)
    rescue Google::Cloud::NotFoundError
      nil
    end
    hop_ensure_negs if existing&.tcp_health_check&.port == HEALTH_CHECK_PORT

    resource = V1::HealthCheck.new(
      name: gcp.health_check_name,
      type: "TCP",
      tcp_health_check: V1::TCPHealthCheck.new(port: HEALTH_CHECK_PORT),
      check_interval_sec: 5,
      timeout_sec: 5,
      healthy_threshold: 2,
      unhealthy_threshold: 2,
    )
    op = if existing
      client.update(project: gcp_project_id, region: gcp_region, health_check: gcp.health_check_name, health_check_resource: resource)
    else
      client.insert(project: gcp_project_id, region: gcp_region, health_check_resource: resource)
    end
    save_gcp_op("health_check", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_health_check
  end

  label def wait_health_check
    poll_and_clear_gcp_op("health_check") { retry_failed_op("health_check", it, :ensure_health_check) }
    hop_ensure_negs
  end

  # One NEG per zone, one at a time: wait_neg comes back here for the next.
  label def ensure_negs
    zone = zones.find { |z| gone? { credential.network_endpoint_groups_client.get(project: gcp_project_id, zone: z, network_endpoint_group: gce_name("neg-#{z}")) } }
    hop_ensure_backend_service unless zone

    op = credential.network_endpoint_groups_client.insert(
      project: gcp_project_id,
      zone:,
      network_endpoint_group_resource: V1::NetworkEndpointGroup.new(
        name: gce_name("neg-#{zone}"),
        network_endpoint_type: "GCE_VM_IP",
        network: network_url,
        subnetwork: subnet_url,
      ),
    )
    save_gcp_op("neg", op_name: op.name, scope: "zone", scope_value: zone)
    hop_wait_neg
  end

  label def wait_neg
    poll_and_clear_gcp_op("neg") { retry_failed_op("neg", it, :ensure_negs) }
    hop_ensure_negs
  end

  label def ensure_backend_service
    hop_ensure_forwarding_rule unless gone? { credential.region_backend_services_client.get(project: gcp_project_id, region: gcp_region, backend_service: gcp.backend_service_name) }

    op = credential.region_backend_services_client.insert(
      project: gcp_project_id,
      region: gcp_region,
      backend_service_resource: V1::BackendService.new(
        name: gcp.backend_service_name,
        protocol: "TCP",
        load_balancing_scheme: "INTERNAL",
        network: network_url,
        health_checks: ["#{region_path}/healthChecks/#{gcp.health_check_name}"],
        connection_draining: V1::ConnectionDraining.new(draining_timeout_sec: 0),
        backends: zones.map { V1::Backend.new(group: "#{project_path}/zones/#{it}/networkEndpointGroups/#{gce_name("neg-#{it}")}", balancing_mode: "CONNECTION") },
      ),
    )
    save_gcp_op("backend_service", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_backend_service
  end

  label def wait_backend_service
    poll_and_clear_gcp_op("backend_service") { retry_failed_op("backend_service", it, :ensure_backend_service) }
    hop_ensure_forwarding_rule
  end

  def get_forwarding_rule
    credential.forwarding_rules_client.get(project: gcp_project_id, region: gcp_region, forwarding_rule: gcp.forwarding_rule_name)
  end

  label def ensure_forwarding_rule
    rule = begin
      get_forwarding_rule
    rescue Google::Cloud::NotFoundError
      nil
    end
    if rule
      start_transaction do
        gcp.update(forwarding_rule_ip: rule.I_p_address)
        hop_ensure_guest_routes
      end
    end

    op = credential.forwarding_rules_client.insert(
      project: gcp_project_id,
      region: gcp_region,
      forwarding_rule_resource: V1::ForwardingRule.new(
        name: gcp.forwarding_rule_name,
        load_balancing_scheme: "INTERNAL",
        I_p_protocol: "TCP",
        all_ports: true,
        ip_version: "IPV4",
        network: network_url,
        subnetwork: subnet_url,
        backend_service: "#{region_path}/backendServices/#{gcp.backend_service_name}",
      ),
    )
    save_gcp_op("forwarding_rule", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_forwarding_rule
  end

  label def wait_forwarding_rule
    poll_and_clear_gcp_op("forwarding_rule") { retry_failed_op("forwarding_rule", it, :ensure_forwarding_rule) }

    ip = get_forwarding_rule.I_p_address
    start_transaction do
      gcp.update(forwarding_rule_ip: ip)
      hop_ensure_guest_routes
    end
  end

  # A passthrough load balancer delivers packets addressed to the forwarding
  # rule IP, which the guest drops on a dynamic NIC without this route.
  label def ensure_guest_routes
    ip = gcp.forwarding_rule_ip.to_s
    netplan = {"network" => {"version" => 2, "vlans" => {GcpDualNicNetplan::USER_INTERFACE => {"routes" => [{"to" => "#{ip}/32", "type" => "local", "table" => 255}]}}}}.to_yaml.delete_prefix("---\n")
    routed = routed_server_vms.select do |vm|
      vm.sshable.cmd(<<~SH, ip:, nic: GcpDualNicNetplan::USER_INTERFACE, path: NETPLAN_PATH, stdin: netplan, timeout: 30)
        set -e
        sudo ip route replace local :ip/32 dev :nic table local
        sudo install -m 600 /dev/null :path
        sudo tee :path >/dev/null
        sudo netplan generate || sudo rm -f :path
      SH
      true
    rescue Sshable::SshError, Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS => e
      Clog.emit("private link service could not add the guest route", {private_link_service_route_failed: {ubid: private_link_service.ubid, vm: vm.ubid, error: e.message}})
      false
    end
    primary = private_link_service.target_vms.first
    if primary && routed.none? { it.id == primary.id }
      Clog.emit("private link service waiting to add the route on the primary", private_link_service)
      nap 15
    end

    hop_ensure_targets
  end

  def neg_endpoints(zone)
    credential.network_endpoint_groups_client
      .list_network_endpoints(project: gcp_project_id, zone:, network_endpoint_group: gce_name("neg-#{zone}"))
      .map { [it.network_endpoint.instance.split("/").last, it.network_endpoint.ip_address] }
  end

  # The primary's VM, once it has an address and a zone.
  def primary_vm
    vm = private_link_service.target_vms.first
    vm if vm&.private_ipv4 && vm.vm_gcp_resource
  end

  # A VM the way NEGs list it.
  def endpoint_of(vm)
    [vm.name, vm.private_ipv4.to_s]
  end

  # Only the primary is a target. It is attached here; remove_stale_targets
  # then detaches what earlier primaries left behind.
  label def ensure_targets
    unless (vm = primary_vm)
      Clog.emit("private link service waiting for the primary", private_link_service)
      nap 10
    end
    primary = endpoint_of(vm)
    zone = vm_zone(vm)
    hop_remove_stale_targets if neg_endpoints(zone).include?(primary)

    op = credential.network_endpoint_groups_client.attach_network_endpoints(
      project: gcp_project_id,
      zone:,
      network_endpoint_group: gce_name("neg-#{zone}"),
      network_endpoint_groups_attach_endpoints_request_resource: V1::NetworkEndpointGroupsAttachEndpointsRequest.new(
        network_endpoints: [V1::NetworkEndpoint.new(instance: primary[0], ip_address: primary[1])],
      ),
    )
    save_gcp_op("attach_target", op_name: op.name, scope: "zone", scope_value: zone)
    hop_wait_target_attached
  end

  label def wait_target_attached
    poll_and_clear_gcp_op("attach_target") { retry_failed_op("attach_target", it, :ensure_targets) }
    hop_remove_stale_targets
  end

  # One zone at a time: wait_stale_targets_removed comes back here for the
  # next. A primary that changed since it was attached goes back a step.
  label def remove_stale_targets
    vm = primary_vm
    actual = zones.to_h { [it, neg_endpoints(it)] }
    hop_ensure_targets unless vm && actual.fetch(vm_zone(vm)).include?(endpoint_of(vm))

    primary = endpoint_of(vm)
    zone, stale = actual.map { |z, endpoints| [z, endpoints - [primary]] }.find { |_, endpoints| !endpoints.empty? }
    hop_ensure_service_attachment unless zone

    op = credential.network_endpoint_groups_client.detach_network_endpoints(
      project: gcp_project_id,
      zone:,
      network_endpoint_group: gce_name("neg-#{zone}"),
      network_endpoint_groups_detach_endpoints_request_resource: V1::NetworkEndpointGroupsDetachEndpointsRequest.new(
        network_endpoints: stale.map { |instance, ip_address| V1::NetworkEndpoint.new(instance:, ip_address:) },
      ),
    )
    save_gcp_op("detach_targets", op_name: op.name, scope: "zone", scope_value: zone)
    hop_wait_stale_targets_removed
  end

  label def wait_stale_targets_removed
    poll_and_clear_gcp_op("detach_targets") { retry_failed_op("detach_targets", it, :remove_stale_targets) }
    hop_remove_stale_targets
  end

  def service_attachment_path
    "#{region_path}/serviceAttachments/#{gcp.service_attachment_name}"
  end

  def nat_subnet_urls
    gcp.nat_subnets_dataset.where(created: true).select_map(:name).map! { "#{region_path}/subnetworks/#{it}" }
  end

  label def ensure_service_attachment
    if gcp.fetch_service_attachment
      start_transaction do
        gcp.update(service_attachment_uri: service_attachment_path)
        hop_ensure_service_attachment_config
      end
    end

    op = credential.service_attachments_client.insert(
      project: gcp_project_id,
      region: gcp_region,
      service_attachment_resource: V1::ServiceAttachment.new(
        name: gcp.service_attachment_name,
        connection_preference: "ACCEPT_MANUAL",
        nat_subnets: nat_subnet_urls,
        target_service: "#{region_path}/forwardingRules/#{gcp.forwarding_rule_name}",
        enable_proxy_protocol: false,
        reconcile_connections: true,
        domain_names: gcp.domain_names,
      ),
    )
    save_gcp_op("service_attachment", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_service_attachment
  end

  label def wait_service_attachment
    poll_and_clear_gcp_op("service_attachment") { retry_failed_op("service_attachment", it, :ensure_service_attachment) }

    start_transaction do
      gcp.update(service_attachment_uri: service_attachment_path)
      hop_ensure_service_attachment_config
    end
  end

  # The accept list GCP has, as the sorted endpoint ID paths
  # reconcile_accept_list returns. An entry that is not an endpoint comes
  # out blank, so it never equals the desired list and is replaced.
  def attachment_accept_list(attachment)
    attachment.consumer_accept_lists.map { PrivateLinkServiceGcpResource.normalize(it.endpoint_url) }.sort!
  end

  # The accept list is always endpoints that are connected right now and
  # that an approved row matches, so nothing the owner typed can make the
  # patch fail: what does not exist is simply not in it. What the join
  # finds on the approved rows is saved with the hop.
  label def ensure_service_attachment_config
    attachment = gcp.fetch_service_attachment
    normalize = PrivateLinkServiceGcpResource.method(:normalize)
    accept, changed = gcp.reconcile_accept_list(attachment.connected_endpoints.to_a)
    as_wanted = attachment.connection_preference == "ACCEPT_MANUAL" &&
      attachment_accept_list(attachment) == accept &&
      attachment.consumer_reject_lists.empty? &&
      attachment.nat_subnets.map(&normalize).sort! == nat_subnet_urls.sort!
    if as_wanted
      Clog.emit("private link service reconciled", private_link_service)
      start_transaction do
        changed.each(&:save_changes)
        hop_wait
      end
    end

    # The client sends every list of the message, empty ones too, which
    # is what empties the accept and reject lists. The domain cannot
    # change, so it goes back as GCP has it.
    op = credential.service_attachments_client.patch(
      project: gcp_project_id,
      region: gcp_region,
      service_attachment: gcp.service_attachment_name,
      service_attachment_resource: V1::ServiceAttachment.new(
        fingerprint: attachment.fingerprint,
        connection_preference: "ACCEPT_MANUAL",
        reconcile_connections: true,
        consumer_accept_lists: accept.map! { V1::ServiceAttachmentConsumerProjectLimit.new(endpoint_url: PrivateLinkServiceGcpResource::COMPUTE_URL_PREFIX + it) },
        consumer_reject_lists: [],
        nat_subnets: nat_subnet_urls.map! { PrivateLinkServiceGcpResource::COMPUTE_URL_PREFIX + it },
        domain_names: attachment.domain_names.to_a,
      ),
    )
    save_gcp_op("service_attachment_config", op_name: op.name, scope: "region", scope_value: gcp_region)
    start_transaction do
      changed.each(&:save_changes)
      hop_wait_service_attachment_config
    end
  end

  # The wait label that follows looks at the connections again at once.
  label def wait_service_attachment_config
    poll_and_clear_gcp_op("service_attachment_config") { retry_failed_op("service_attachment_config", it, :ensure_service_attachment_config) }

    Clog.emit("private link service reconciled", private_link_service)
    hop_wait
  end

  label def wait
    when_reconcile_set? do
      start_transaction do
        decr_reconcile
        register_deadline("wait", 20 * 60, message: "finish reconciling")
        hop_ensure_psc_subnet
      end
    end

    when_update_permissions_set? do
      start_transaction do
        decr_update_permissions
        register_deadline("wait", 10 * 60, message: "finish updating permissions")
        hop_ensure_service_attachment_config
      end
    end

    when_reconcile_connections_set? do
      start_transaction do
        decr_reconcile_connections
        hop_reconcile_connections
      end
    end

    hop_reconcile_connections
  end

  # Also the periodic check: connection mirror, NAT capacity, guest routes.
  label def reconcile_connections
    # Joins the connections to the approved rows; the attachment is patched
    # only when that gives another accept list than it has. A missing
    # attachment says nothing about the connections, so it is left alone.
    attachment = gcp.fetch_service_attachment
    accept, changed = gcp.reconcile_accept_list(attachment ? attachment.connected_endpoints.to_a : [])
    hop_ensure_service_attachment_config if attachment && accept != attachment_accept_list(attachment)

    if attachment
      # The free addresses GCP counts in the NAT subnets, which leaves out
      # the ones it reserves and the ones connections hold.
      free = gcp.nat_subnets_dataset.where(created: true).select_map(:name).sum do |subnetwork|
        credential.subnetworks_client.get(project: gcp_project_id, region: gcp_region, subnetwork:, views: "WITH_UTILIZATION")
          .utilization_details.ipv4_utilizations.sum(&:total_free_ip)
      end
      if free <= 2
        Clog.emit("private link service growing its PSC NAT range", {private_link_service_nat_growth: {ubid: private_link_service.ubid, free:}})
        hop_allocate_psc_subnet
      end
    end

    # A server that cannot be reached is taken as having the route.
    ip = gcp.forwarding_rule_ip.to_s
    routes_in_place = routed_server_vms.all? do |vm|
      !vm.sshable.cmd("ip -4 -o route show table local :ip/32 dev :nic", ip:, nic: GcpDualNicNetplan::USER_INTERFACE, timeout: 15).strip.empty?
    rescue Sshable::SshError, Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS
      true
    end
    hop_ensure_guest_routes unless routes_in_place

    # The labels hopped to above join the connections again.
    nap_hop(REFRESH_SECONDS, :wait) if changed.empty?
    start_transaction do
      changed.each(&:save_changes)
      nap_hop(REFRESH_SECONDS, :wait)
    end
  end

  label def destroy
    start_transaction do
      decr_destroy
      register_deadline(nil, 20 * 60, message: "finish destroying")
      hop_delete_service_attachment
    end
  end

  def delete_unless_gone
    yield
  rescue Google::Cloud::NotFoundError
    nil
  end

  label def delete_service_attachment
    op = delete_unless_gone { credential.service_attachments_client.delete(project: gcp_project_id, region: gcp_region, service_attachment: gcp.service_attachment_name) }
    hop_delete_forwarding_rule unless op

    save_gcp_op("delete_service_attachment", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_service_attachment_deleted
  end

  label def wait_service_attachment_deleted
    poll_and_clear_gcp_op("delete_service_attachment") { retry_failed_op("delete_service_attachment", it, :delete_service_attachment) }
    hop_delete_forwarding_rule
  end

  label def delete_forwarding_rule
    op = delete_unless_gone { credential.forwarding_rules_client.delete(project: gcp_project_id, region: gcp_region, forwarding_rule: gcp.forwarding_rule_name) }
    hop_delete_backend_service unless op

    save_gcp_op("delete_forwarding_rule", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_forwarding_rule_deleted
  end

  label def wait_forwarding_rule_deleted
    poll_and_clear_gcp_op("delete_forwarding_rule") { retry_failed_op("delete_forwarding_rule", it, :delete_forwarding_rule) }
    hop_delete_backend_service
  end

  label def delete_backend_service
    op = delete_unless_gone { credential.region_backend_services_client.delete(project: gcp_project_id, region: gcp_region, backend_service: gcp.backend_service_name) }
    hop_delete_negs unless op

    save_gcp_op("delete_backend_service", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_backend_service_deleted
  end

  label def wait_backend_service_deleted
    poll_and_clear_gcp_op("delete_backend_service") { retry_failed_op("delete_backend_service", it, :delete_backend_service) }
    hop_delete_negs
  end

  # One NEG at a time, the first that still exists: wait_neg_deleted comes
  # back here for the next.
  label def delete_negs
    zones.each do |zone|
      op = delete_unless_gone { credential.network_endpoint_groups_client.delete(project: gcp_project_id, zone:, network_endpoint_group: gce_name("neg-#{zone}")) }
      next unless op

      save_gcp_op("delete_neg", op_name: op.name, scope: "zone", scope_value: zone)
      hop_wait_neg_deleted
    end
    hop_remove_guest_routes
  end

  label def wait_neg_deleted
    poll_and_clear_gcp_op("delete_neg") { retry_failed_op("delete_neg", it, :delete_negs) }
    hop_delete_negs
  end

  # Tried on every server: removing a route that is not there does nothing.
  label def remove_guest_routes
    if (ip = gcp.forwarding_rule_ip)
      servers = private_link_service.postgres_resource&.servers || [].freeze
      servers.map(&:vm).each do |vm|
        vm.sshable.cmd(<<~SH, ip: ip.to_s, nic: GcpDualNicNetplan::USER_INTERFACE, path: NETPLAN_PATH, timeout: 30)
          sudo ip route del local :ip/32 dev :nic table local || true
          sudo rm -f :path
          sudo netplan generate || true
        SH
      rescue Sshable::SshError, Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS => e
        Clog.emit("private link service could not remove the guest route", {private_link_service_route_failed: {ubid: private_link_service.ubid, vm: vm.ubid, error: e.message}})
      end
    end
    hop_delete_health_check
  end

  label def delete_health_check
    op = delete_unless_gone { credential.region_health_checks_client.delete(project: gcp_project_id, region: gcp_region, health_check: gcp.health_check_name) }
    hop_delete_firewall_rules unless op

    save_gcp_op("delete_health_check", op_name: op.name, scope: "region", scope_value: gcp_region)
    hop_wait_health_check_deleted
  end

  label def wait_health_check_deleted
    poll_and_clear_gcp_op("delete_health_check") { retry_failed_op("delete_health_check", it, :delete_health_check) }
    hop_delete_firewall_rules
  end

  label def delete_firewall_rules
    if (priority = gcp.firewall_priority)
      remove_firewall_policy_rule(priority)
      remove_firewall_policy_rule(priority + 1)
    end
    hop_delete_psc_subnets
  end

  # One subnet at a time, the first that still exists:
  # wait_psc_subnet_deleted comes back here for the next. The rows go with
  # the service.
  label def delete_psc_subnets
    gcp.nat_subnets.each do |row|
      op = delete_unless_gone { credential.subnetworks_client.delete(project: gcp_project_id, region: gcp_region, subnetwork: row.name) }
      next unless op

      save_gcp_op("delete_psc_subnet", op_name: op.name, scope: "region", scope_value: gcp_region)
      hop_wait_psc_subnet_deleted
    end

    Clog.emit("private link service destroyed", private_link_service)
    start_transaction do
      private_link_service.destroy
      pop "private link service destroyed"
    end
  end

  label def wait_psc_subnet_deleted
    poll_and_clear_gcp_op("delete_psc_subnet") { retry_failed_op("delete_psc_subnet", it, :delete_psc_subnets) }
    hop_delete_psc_subnets
  end
end

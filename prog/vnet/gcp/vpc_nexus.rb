# frozen_string_literal: true

class Prog::Vnet::Gcp::VpcNexus < Prog::Base
  include GcpLro
  include GcpFirewallPolicy

  subject_is :gcp_vpc
  frame_accessor :pending_assoc_names, :remove_assoc_resource_name, :pending_tag_key_names,
    :pending_tag_value_names, :delete_tv, :delete_tk, :verify_assoc_try, :tag_value_retry

  RFC1918_RANGES = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"].freeze
  GCE_INTERNAL_IPV6_RANGES = ["fd20::/20"].freeze
  DENY_RULE_BASE_PRIORITY = 65534
  MANAGEMENT_SSH_ALLOW_PRIORITY = 1000
  MANAGEMENT_EGRESS_DENY_PRIORITY = 1002
  IAP_TCP_FORWARDING_RANGES = ["35.235.240.0/20", "2600:2d00:1:7::/64"].freeze
  DENY_RULE_DIRECTIONS = {"INGRESS" => :src_ip_ranges, "EGRESS" => :dest_ip_ranges}.freeze
  VERIFY_ASSOC_MAX_TRIES = 5
  DELETE_TAG_VALUE_MAX_TRIES = 30

  def self.assemble(project_id, location_id, dedicated_for_subnet_id: nil, is_management: false)
    unless (project = Project[project_id])
      fail "No existing project"
    end

    unless (location = Location[location_id])
      fail "No existing location"
    end

    name = if dedicated_for_subnet_id
      # Dedicated VPCs share project+location with other VPCs but
      # need a unique GCP-side network name; key off the owning
      # subnet's ubid so each dedicated VPC maps to its own GCP
      # network and firewall policy.
      "ubicloud-vpc-#{UBID.from_uuidish(dedicated_for_subnet_id)}"
    else
      "ubicloud-#{project.ubid}-#{location.ubid}"
    end

    DB.transaction do
      vpc = GcpVpc.create(
        project_id: project.id,
        location_id: location.id,
        name:,
        dedicated_for_subnet_id:,
        is_management:,
      )
      Strand.create_with_id(vpc, prog: "Vnet::Gcp::VpcNexus", label: "start")
    end
  end

  # These labels call the GCP API, so they run outside a transaction. Their
  # database writes go in start_transaction.
  def transaction_around_run?
    case strand.label
    when "create_vpc", "wait_create_vpc", "create_firewall_policy", "wait_firewall_policy_created", "associate_firewall_policy", "wait_firewall_policy_associated", "create_vpc_deny_rules", "create_management_rules", "create_iap_dest_group"
      false
    else
      true
    end
  end

  label def start
    register_deadline("wait", 5 * 60, message: "finish setup")
    hop_create_vpc
  end

  label def create_vpc
    op = credential.networks_client.insert(
      project: gcp_project_id,
      network_resource: Google::Cloud::Compute::V1::Network.new(
        name: gcp_vpc.name,
        description: "Ubicloud VPC network for #{gcp_vpc.name} [Ubicloud=#{Config.provider_resource_tag_value}]",
        auto_create_subnetworks: false,
        routing_config: Google::Cloud::Compute::V1::NetworkRoutingConfig.new(
          routing_mode: "REGIONAL",
        ),
      ),
    )
    save_gcp_op("create_vpc", op_name: op.name, scope: "global")
    hop_wait_create_vpc
  rescue Google::Cloud::AlreadyExistsError
    # Another strand already created the VPC; cache the self_link and skip
    # the wait.
    network = credential.networks_client.get(project: gcp_project_id, network: gcp_vpc.name)
    start_transaction do
      cache_network_self_link(network)
      emit_vpc_created
      hop_create_firewall_policy
    end
  end

  label def wait_create_vpc
    poll_and_clear_gcp_op("create_vpc") do |op|
      credential.networks_client.get(project: gcp_project_id, network: gcp_vpc.name)
      Clog.emit("GCP LRO error but resource exists",
        {gcp_lro_recovered: {resource: "VPC #{gcp_vpc.name}", error: op_error_message(op)}})
    rescue Google::Cloud::NotFoundError
      Clog.emit("GCP VPC creation LRO failed, clearing op and retrying",
        {gcp_vpc_retry: {vpc: gcp_vpc.name, error: op_error_message(op)}})
      clear_gcp_op("create_vpc")
      hop_create_vpc
    end

    network = credential.networks_client.get(project: gcp_project_id, network: gcp_vpc.name)
    start_transaction do
      cache_network_self_link(network)
      emit_vpc_created
      hop_create_firewall_policy
    end
  end

  label def create_firewall_policy
    op = credential.network_firewall_policies_client.insert(
      project: gcp_project_id,
      firewall_policy_resource: Google::Cloud::Compute::V1::FirewallPolicy.new(
        name: firewall_policy_name,
        description: "Ubicloud network firewall policy for #{gcp_vpc.name} [Ubicloud=#{Config.provider_resource_tag_value}]",
      ),
    )
    save_gcp_op("create_fw_policy", op_name: op.name, scope: "global")
    hop_wait_firewall_policy_created
  rescue Google::Cloud::AlreadyExistsError
    # Concurrent strand or prior-run insert already landed. Skip ahead.
    emit_firewall_policy_created
    hop_associate_firewall_policy
  end

  label def wait_firewall_policy_created
    poll_and_clear_gcp_op("create_fw_policy") do |op|
      get_firewall_policy
      Clog.emit("GCP LRO error but resource exists",
        {gcp_lro_recovered: {resource: "firewall policy #{firewall_policy_name}", error: op_error_message(op)}})
    rescue Google::Cloud::NotFoundError
      raise "GCP firewall policy #{firewall_policy_name} creation failed: #{op_error_message(op)}"
    end

    emit_firewall_policy_created
    hop_associate_firewall_policy
  end

  label def associate_firewall_policy
    vpc_target = "projects/#{gcp_project_id}/global/networks/#{gcp_vpc.name}"
    policy = get_firewall_policy
    if policy.associations.any? { |a| a.attachment_target == vpc_target }
      emit_firewall_policy_association_created
      hop_create_vpc_deny_rules
    end

    assoc_op = credential.network_firewall_policies_client.add_association(
      project: gcp_project_id,
      firewall_policy: firewall_policy_name,
      firewall_policy_association_resource: Google::Cloud::Compute::V1::FirewallPolicyAssociation.new(
        name: gcp_vpc.name,
        attachment_target: vpc_target,
      ),
    )
    save_gcp_op("associate_fw_policy", op_name: assoc_op.name, scope: "global")
    hop_wait_firewall_policy_associated
  rescue Google::Cloud::AlreadyExistsError
    verify_firewall_policy_associated_with_vpc!(vpc_target)
  rescue Google::Cloud::InvalidArgumentError => e
    case e.message
    when /already exists/
      verify_firewall_policy_associated_with_vpc!(vpc_target)
    when /is not ready/
      Clog.emit("GCP resource not ready for association, will retry",
        {gcp_resource_not_ready: Util.exception_to_hash(e, into: {policy: firewall_policy_name, vpc: gcp_vpc.name})})
      nap 5
    else
      raise
    end
  end

  label def wait_firewall_policy_associated
    poll_and_clear_gcp_op("associate_fw_policy") do |op|
      vpc_target = "projects/#{gcp_project_id}/global/networks/#{gcp_vpc.name}"
      policy = get_firewall_policy
      if policy.associations.any? { |a| a.attachment_target == vpc_target }
        Clog.emit("GCP LRO error but firewall policy association exists",
          {gcp_lro_recovered: {resource: "firewall policy association #{firewall_policy_name}", error: op_error_message(op)}})
      else
        Clog.emit("GCP firewall policy association LRO failed, clearing op and retrying",
          {gcp_assoc_retry: {policy: firewall_policy_name, vpc: gcp_vpc.name, error: op_error_message(op)}})
        clear_gcp_op("associate_fw_policy")
        hop_create_firewall_policy
      end
    end
    emit_firewall_policy_association_created
    hop_create_vpc_deny_rules
  end

  label def create_vpc_deny_rules
    hop_create_management_rules if gcp_vpc.is_management

    # 2 address families x 2 directions = 4 rules. Priorities walk down
    # from DENY_RULE_BASE_PRIORITY in the order emitted (IPv4 ingress,
    # IPv4 egress, IPv6 ingress, IPv6 egress).
    priority = DENY_RULE_BASE_PRIORITY
    [RFC1918_RANGES, GCE_INTERNAL_IPV6_RANGES].each do |ranges|
      DENY_RULE_DIRECTIONS.each do |direction, ip_arg|
        ensure_firewall_policy_rule(priority:, direction:, action: "deny", layer4_configs: [{ip_protocol: "all"}], **{ip_arg => ranges})
        priority -= 1
      end
    end

    hop_wait
  end

  label def create_management_rules
    cidrs = Config.control_plane_outbound_cidrs
    cidrs += IAP_TCP_FORWARDING_RANGES if Config.gcp_postgres_mgmt_iap
    ipv6_cidrs, ipv4_cidrs = cidrs.partition { it.include?(":") }
    [ipv4_cidrs, ipv6_cidrs].each_with_index do |cidrs, i|
      priority = MANAGEMENT_SSH_ALLOW_PRIORITY + i
      if cidrs.empty?
        remove_firewall_policy_rule(priority)
      else
        ensure_firewall_policy_rule(priority:, direction: "INGRESS", action: "allow", src_ip_ranges: cidrs, layer4_configs: [{ip_protocol: "tcp", ports: ["22"]}])
      end
    end

    [["0.0.0.0/0"], ["::/0"]].each_with_index do |ranges, i|
      ensure_firewall_policy_rule(priority: MANAGEMENT_EGRESS_DENY_PRIORITY + i, direction: "EGRESS", action: "deny", dest_ip_ranges: ranges, layer4_configs: [{ip_protocol: "all"}])
    end

    hop_create_iap_dest_group if Config.gcp_postgres_mgmt_iap
    hop_wait
  end

  label def create_iap_dest_group
    begin
      credential.iap_client.create_project_iap_tunnel_location_dest_group(iap_dest_group_parent,
        Google::Apis::IapV1::TunnelDestGroup.new(cidrs: [gcp_vpc.dedicated_for_private_subnet.net4.to_s]), tunnel_dest_group_id: gcp_vpc.name)
    rescue Google::Apis::ClientError => e
      raise unless e.status_code == 409
    end
    hop_wait
  end

  label def wait
    when_destroy_set? do
      hop_destroy
    end

    when_update_firewall_rules_set? do
      hop_update_firewall_rules
    end

    nap 60 * 60 * 24 * 365
  end

  label def update_firewall_rules
    # Pop returns to wait; firewall-rule sync owns its own frame for
    # CRM LRO pending-op bookkeeping (pending_tag_key_crm_op, etc.).
    decr_update_firewall_rules
    hop_create_management_rules if gcp_vpc.is_management
    hop_push :wait, Prog::Vnet::Gcp::VpcUpdateFirewallRules, label: "update_firewall_rules"
  end

  label def destroy
    decr_destroy

    # Serializes with the attach decision in SubnetNexus#start.
    gcp_vpc.lock!(:no_key_update)

    unless gcp_vpc.private_subnets_dataset.empty?
      Clog.emit("Dropping VPC destroy, subnets are attached", gcp_vpc)
      decr_destroying
      hop_wait
    end

    register_deadline("destroy", 10 * 60, message: "finish destroying")
    hop_delete_iap_dest_group if gcp_vpc.is_management && Config.gcp_postgres_mgmt_iap
    hop_enumerate_destroy_state
  end

  label def delete_iap_dest_group
    begin
      credential.iap_client.delete_project_iap_tunnel_location_dest_group("#{iap_dest_group_parent}/destGroups/#{gcp_vpc.name}")
    rescue Google::Apis::ClientError => e
      raise unless e.status_code == 404
    end
    hop_enumerate_destroy_state
  end

  label def enumerate_destroy_state
    network_self_link = gcp_vpc.network_self_link
    pending_tag_key_names = if network_self_link
      credential.crm_client
        .fetch_all(items: :tag_keys) { |token, s| s.list_tag_keys(parent: "projects/#{gcp_project_id}", page_token: token) }
        .select { |tk|
          tk.short_name.start_with?("ubicloud-fw-") &&
            tk.purpose == "GCE_FIREWALL" &&
            tk.purpose_data&.dig("network") == network_self_link
        }.map(&:name)
    else
      [].freeze
    end

    policy_exists = true
    pending_assoc_names = begin
      policy = get_firewall_policy
      policy.associations.map(&:name)
    rescue Google::Cloud::NotFoundError
      policy_exists = false
      []
    end

    self.pending_tag_key_names = pending_tag_key_names
    self.pending_tag_value_names = []
    self.pending_assoc_names = pending_assoc_names

    if pending_assoc_names.any?
      hop_remove_policy_associations
    elsif policy_exists
      hop_delete_firewall_policy_op
    else
      hop_delete_firewall_tag_values_start
    end
  end

  label def remove_policy_associations
    pending = pending_assoc_names
    assoc_name = pending.first
    new_pending = pending.drop(1)

    begin
      op = credential.network_firewall_policies_client.remove_association(
        project: gcp_project_id,
        firewall_policy: firewall_policy_name,
        name: assoc_name,
      )
    rescue Google::Cloud::NotFoundError
      Clog.emit("GCP firewall policy association already gone; proceeding",
        {gcp_firewall_assoc_already_gone: {policy: firewall_policy_name, association: assoc_name}})
      self.pending_assoc_names = new_pending
      if new_pending.any?
        hop_remove_policy_associations
      else
        hop_delete_firewall_policy_op
      end
    end

    save_gcp_op("remove_assoc", op_name: op.name, scope: "global")
    self.pending_assoc_names = new_pending
    self.remove_assoc_resource_name = assoc_name
    hop_wait_policy_association_removed
  end

  label def wait_policy_association_removed
    assoc_name = remove_assoc_resource_name
    poll_and_clear_gcp_op("remove_assoc") do |err_op|
      begin
        policy = get_firewall_policy
      rescue Google::Cloud::NotFoundError
        Clog.emit("GCP firewall policy already gone despite LRO error; proceeding",
          {gcp_firewall_policy_already_gone: {policy: firewall_policy_name, lro_error: op_error_message(err_op)}})
        next
      end
      if policy.associations.any? { |a| a.name == assoc_name }
        raise "GCE firewall policy association #{assoc_name} removal LRO failed (association still present): #{op_error_message(err_op)}"
      end
      Clog.emit("GCP firewall policy association already gone despite LRO error; proceeding",
        {gcp_firewall_assoc_already_gone: {policy: firewall_policy_name, association: assoc_name, lro_error: op_error_message(err_op)}})
    end

    self.remove_assoc_resource_name = nil
    if pending_assoc_names.any?
      hop_remove_policy_associations
    else
      hop_delete_firewall_policy_op
    end
  end

  label def delete_firewall_policy_op
    begin
      op = credential.network_firewall_policies_client.delete(
        project: gcp_project_id,
        firewall_policy: firewall_policy_name,
      )
    rescue Google::Cloud::NotFoundError
      Clog.emit("GCP firewall policy already gone; proceeding",
        {gcp_firewall_policy_already_gone: {policy: firewall_policy_name}})
      hop_delete_firewall_tag_values_start
    end

    save_gcp_op("delete_fw_policy", op_name: op.name, scope: "global")
    hop_wait_firewall_policy_deleted
  end

  label def wait_firewall_policy_deleted
    drift = false
    poll_and_clear_gcp_op("delete_fw_policy") do |err_op|
      begin
        policy = get_firewall_policy
      rescue Google::Cloud::NotFoundError
        Clog.emit("GCP firewall policy already gone despite LRO error; proceeding",
          {gcp_firewall_policy_already_gone: {policy: firewall_policy_name, lro_error: op_error_message(err_op)}})
        next
      end

      if policy.associations.any?
        Clog.emit("GCP firewall policy still has associations after LRO; re-enumerating",
          {gcp_firewall_policy_drift: {policy: firewall_policy_name, associations: policy.associations.map(&:name), lro_error: op_error_message(err_op)}})
        drift = true
        next
      end

      raise "GCE firewall policy #{firewall_policy_name} deletion LRO failed (policy still present, no pending associations): #{op_error_message(err_op)}"
    end

    if drift
      hop_enumerate_destroy_state
    else
      hop_delete_firewall_tag_values_start
    end
  end

  label def delete_firewall_tag_values_start
    pending_tk = pending_tag_key_names
    if pending_tk.empty?
      hop_delete_vpc_network_op
    end

    tk_name = pending_tk.first
    tv_names = credential.crm_client
      .fetch_all(items: :tag_values) { |token, s| s.list_tag_values(parent: tk_name, page_token: token) }
      .map(&:name)
    self.pending_tag_value_names = tv_names
    hop_delete_firewall_tag_values
  end

  label def delete_firewall_tag_values
    pending_tv = pending_tag_value_names
    if pending_tv.empty?
      hop_delete_firewall_tag_key_current
    end

    # GCE reaps a tag value's bindings asynchronously once the tagged
    # instances go away, and a delete fails while any remain.
    nap 10 if (tvr = tag_value_retry) && Time.now.to_i < tvr["at"]

    tv_name = pending_tv.first
    new_pending = pending_tv.drop(1)

    begin
      op = credential.crm_client.delete_tag_value(tv_name)
    rescue Google::Apis::ClientError => e
      raise unless e.status_code == 404
      Clog.emit("GCP tag value already gone; proceeding",
        {gcp_tag_value_already_gone: {tag_value: tv_name}})
      self.pending_tag_value_names = new_pending
      self.tag_value_retry = nil
      hop_delete_firewall_tag_values
    end

    self.pending_tag_value_names = new_pending
    self.delete_tv = {"op_name" => op.name, "name" => tv_name}
    hop_wait_firewall_tag_value_deleted
  end

  label def wait_firewall_tag_value_deleted
    op_name = delete_tv["op_name"]
    tv_name = delete_tv["name"]
    op = credential.crm_client.get_operation(op_name)
    nap 5 unless op.done?

    if op.error
      begin
        credential.crm_client.get_tag_value(tv_name)
      rescue Google::Apis::ClientError => e
        raise unless e.status_code == 404
        Clog.emit("GCP tag value already gone despite LRO error; proceeding",
          {gcp_tag_value_already_gone: {tag_value: tv_name, lro_error: op.error.message}})
        self.delete_tv = nil
        self.tag_value_retry = nil
        hop_delete_firewall_tag_values
      end

      # A finished LRO keeps its error, so only a fresh delete can progress.
      try = (tag_value_retry&.fetch("try") || 0) + 1
      if try >= DELETE_TAG_VALUE_MAX_TRIES
        raise "GCP tag value #{tv_name} deletion failed after #{try} attempts: #{op.error.message}"
      end

      Clog.emit("GCP tag value deletion LRO failed; re-issuing delete",
        {gcp_tag_value_retry: {tag_value: tv_name, try:, lro_error: op.error.message}})
      self.pending_tag_value_names = [tv_name, *pending_tag_value_names]
      self.tag_value_retry = {"at" => Time.now.to_i + 10, "try" => try}
      self.delete_tv = nil
      hop_delete_firewall_tag_values
    end

    self.delete_tv = nil
    self.tag_value_retry = nil
    hop_delete_firewall_tag_values
  end

  label def delete_firewall_tag_key_current
    pending_tk = pending_tag_key_names
    tk_name = pending_tk.first

    begin
      op = credential.crm_client.delete_tag_key(tk_name)
    rescue Google::Apis::ClientError => e
      raise unless e.status_code == 404
      Clog.emit("GCP tag key already gone; proceeding",
        {gcp_tag_key_already_gone: {tag_key: tk_name}})
      self.pending_tag_key_names = pending_tk.drop(1)
      hop_delete_firewall_tag_values_start
    end

    self.delete_tk = {"op_name" => op.name, "name" => tk_name}
    hop_wait_firewall_tag_key_deleted
  end

  label def wait_firewall_tag_key_deleted
    op_name = delete_tk["op_name"]
    tk_name = delete_tk["name"]
    op = credential.crm_client.get_operation(op_name)
    nap 5 unless op.done?

    if op.error
      begin
        credential.crm_client.get_tag_key(tk_name)
      rescue Google::Apis::ClientError => e
        raise unless e.status_code == 404
        Clog.emit("GCP tag key already gone despite LRO error; proceeding",
          {gcp_tag_key_already_gone: {tag_key: tk_name, lro_error: op.error.message}})
        self.pending_tag_key_names = pending_tag_key_names.drop(1)
        self.delete_tk = nil
        hop_delete_firewall_tag_values_start
      end

      if op.error.code == 9
        Clog.emit("GCP tag key has new children after LRO; re-draining values",
          {gcp_tag_key_drift: {tag_key: tk_name, lro_error: op.error.message}})
        self.delete_tk = nil
        hop_delete_firewall_tag_values_start
      end

      raise "GCP tag key #{tk_name} deletion LRO failed (tag key still present): #{op.error.message}"
    end

    self.pending_tag_key_names = pending_tag_key_names.drop(1)
    self.delete_tk = nil
    hop_delete_firewall_tag_values_start
  end

  label def delete_vpc_network_op
    begin
      op = credential.networks_client.delete(
        project: gcp_project_id,
        network: gcp_vpc.name,
      )
    rescue Google::Cloud::NotFoundError
      Clog.emit("GCP VPC network already gone; proceeding",
        {gcp_vpc_already_gone: {network: gcp_vpc.name}})
      hop_finalize_destroy
    end

    save_gcp_op("delete_vpc", op_name: op.name, scope: "global")
    hop_wait_vpc_network_deleted
  end

  label def wait_vpc_network_deleted
    poll_and_clear_gcp_op("delete_vpc") do |err_op|
      begin
        get_vpc_network
      rescue Google::Cloud::NotFoundError
        Clog.emit("GCP VPC network already gone despite LRO error; proceeding",
          {gcp_vpc_already_gone: {network: gcp_vpc.name, lro_error: op_error_message(err_op)}})
        next
      end
      raise "GCE VPC network #{gcp_vpc.name} deletion LRO failed (network still present): #{op_error_message(err_op)}"
    end

    hop_finalize_destroy
  end

  label def finalize_destroy
    begin
      get_vpc_network
    rescue Google::Cloud::NotFoundError
      gcp_vpc.destroy
      pop "vpc destroyed"
    end
    nap 10
  end

  private

  def get_vpc_network
    credential.networks_client.get(project: gcp_project_id, network: gcp_vpc.name)
  end

  def get_firewall_policy
    credential.network_firewall_policies_client.get(
      project: gcp_project_id,
      firewall_policy: firewall_policy_name,
    )
  end

  def firewall_policy_name
    gcp_vpc.name
  end

  def emit_vpc_created
    Clog.emit("GCP VPC created", {gcp_vpc_created: gcp_vpc.name})
  end

  def emit_firewall_policy_created
    Clog.emit("GCP firewall policy created", {gcp_firewall_policy_created: firewall_policy_name})
  end

  # Encodes (association_name, policy_name) so the e2e cleanup action can
  # split them and call `gcloud network-firewall-policies associations
  # delete --firewall-policy=POLICY --name=NAME`. Today both names equal
  # gcp_vpc.name, but cleanup parses the pair without assuming that.
  def emit_firewall_policy_association_created
    Clog.emit("GCP firewall policy association created",
      {gcp_firewall_policy_association_created: "#{gcp_vpc.name}@#{firewall_policy_name}"})
  end

  def verify_firewall_policy_associated_with_vpc!(vpc_target)
    policy = get_firewall_policy
    if policy.associations.any? { |a| a.attachment_target == vpc_target }
      emit_firewall_policy_association_created
      self.verify_assoc_try = 0
      hop_create_vpc_deny_rules
    end

    current_associations = policy.associations.map { |a| {name: a.name, attachment_target: a.attachment_target} }
    try = (verify_assoc_try || 0) + 1
    if try >= VERIFY_ASSOC_MAX_TRIES
      raise "GCP firewall policy #{firewall_policy_name} association with VPC #{gcp_vpc.name} (#{vpc_target}) not present after #{try} attempts; current associations: #{current_associations.inspect}"
    end

    Clog.emit("GCP firewall policy association missing after already-exists rescue", {
      gcp_assoc_missing: {
        policy: firewall_policy_name,
        vpc: gcp_vpc.name,
        vpc_target:,
        try:,
        current_associations:,
      },
    })
    self.verify_assoc_try = try
    nap 5
  end

  def cache_network_self_link(network)
    return if gcp_vpc.network_self_link
    gcp_vpc.update(network_self_link: "https://www.googleapis.com/compute/v1/projects/#{gcp_project_id}/global/networks/#{network.id}")
  end

  def credential
    @credential ||= gcp_vpc.location.location_credential_gcp
  end

  def gcp_project_id
    @gcp_project_id ||= credential.project_id
  end

  def iap_dest_group_parent
    "projects/#{gcp_project_id}/iap_tunnel/locations/#{gcp_vpc.location.name.delete_prefix("gcp-")}"
  end
end

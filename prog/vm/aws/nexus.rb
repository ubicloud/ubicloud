# frozen_string_literal: true

class Prog::Vm::Aws::Nexus < Prog::Base
  subject_is :vm, :aws_instance
  frame_reader :alternative_families, :nested_virtualization, :private_subnet_id, :required_availability_zone, :use_eip, :create_network_interface, :swap_size_bytes
  frame_accessor :unsupported_azs, :exclude_availability_zones, :use_separate_management_nic, :ssh_port_open, :instance_checked_at

  NETWORKD_DROPINS = <<~SCRIPT
    mkdir -p /etc/systemd/network/10-netplan-mgmt-nic.network.d
    cat > /etc/systemd/network/10-netplan-mgmt-nic.network.d/10-ubicloud-ipv6.conf <<'CONF'
    [IPv6AcceptRA]
    RouteTable=100
    CONF
  SCRIPT

  def before_destroy
    register_deadline(nil, 5 * 60, message: "finish destroying")
    vm.active_billing_records.each(&:finalize)
  end

  label def start
    nap 1 unless vm.nics.all? { it.strand.label == "wait" }
    register_deadline("wait", 10 * 60, message: "finish setup")
    # Cloudwatch is not needed for runner instances
    hop_create_instance if is_runner?

    assume_role_policy_document = {
      Version: "2012-10-17",
      Statement: [
        {
          Effect: "Allow",
          Principal: {Service: "ec2.amazonaws.com"},
          Action: "sts:AssumeRole",
        },
      ],
    }.to_json

    ignore_invalid_entity do
      iam_client.create_role({role_name:, assume_role_policy_document:, tags: Util.aws_tags(role_name)})
    end

    hop_create_role_policy
  end

  label def create_role_policy
    policy_document = {
      Version: "2012-10-17",
      Statement: [
        {
          Effect: "Allow",
          Action: [
            "logs:CreateLogStream",
            "logs:PutLogEvents",
            "logs:CreateLogGroup",
          ],
          Resource: [
            "arn:aws:logs:*:*:log-group:/#{vm.name}/auth:log-stream:*",
            "arn:aws:logs:*:*:log-group:/#{vm.name}/postgresql:log-stream:*",
          ],
        },
        {
          Effect: "Allow",
          Action: "logs:DescribeLogStreams",
          Resource: [
            "arn:aws:logs:*:*:log-group:/#{vm.name}/auth:*",
            "arn:aws:logs:*:*:log-group:/#{vm.name}/postgresql:*",
          ],
        },
        {
          Effect: "Allow",
          Action: "guardduty:SendSecurityTelemetry",
          Resource: "*",
        },
      ],
    }.to_json

    ignore_invalid_entity do
      iam_client.create_policy({policy_name:, policy_document:, tags: Util.aws_tags(policy_name)})
    end

    hop_attach_role_policy
  end

  label def attach_role_policy
    ignore_invalid_entity do
      iam_client.attach_role_policy({role_name:, policy_arn: cloudwatch_policy.arn})
    end

    hop_create_instance_profile
  end

  label def create_instance_profile
    ignore_invalid_entity do
      iam_client.create_instance_profile({instance_profile_name:, tags: Util.aws_tags(instance_profile_name)})
    end

    hop_add_role_to_instance_profile
  end

  label def add_role_to_instance_profile
    ignore_invalid_entity do
      iam_client.add_role_to_instance_profile({instance_profile_name:, role_name:})
    end

    hop_wait_instance_profile_created
  end

  label def wait_instance_profile_created
    begin
      iam_client.get_instance_profile({instance_profile_name:})
    rescue Aws::IAM::Errors::NoSuchEntity
      nap 1
    end
    hop_create_instance
  end

  label def create_instance
    public_keys = vm.sshable.keys.map(&:public_key) + (vm.project.get_ff_vm_public_ssh_keys || [])

    # Accumulate commands to run as a part of cloud-init.
    runcmd = ["usermod -L ubuntu"]

    if use_separate_management_nic
      runcmd << dual_nic_netplan_script(
        vm.management_nic.nic_aws_resource,
        vm.user_nic.nic_aws_resource,
      )
    end

    instance_market_options = nil
    if is_runner?
      instance_market_options = if Config.github_runner_aws_spot_instance_enabled
        spot_options = {
          spot_instance_type: "one-time",
          instance_interruption_behavior: "terminate",
        }
        if Config.github_runner_aws_spot_instance_max_price_per_vcpu > 0
          # Not setting max_price means you'll pay up to the on-demand price,
          spot_options[:max_price] = (vm.vcpus * Config.github_runner_aws_spot_instance_max_price_per_vcpu * 60).to_s
        end
        {market_type: "spot", spot_options:}
      end
    end

    cloud_config = {
      "users" => [
        "default",
        {
          "name" => vm.unix_user,
          "groups" => "sudo",
          "sudo" => "ALL=(ALL:ALL) NOPASSWD:ALL",
          "shell" => "/bin/bash",
          "ssh_authorized_keys" => public_keys,
        },
      ],
      "runcmd" => runcmd,
    }

    if swap_size_bytes
      cloud_config["swap"] = {"filename" => "/swapfile", "size" => swap_size_bytes}
    end

    user_data = "#cloud-config\n" + cloud_config.to_yaml.delete_prefix("---\n")

    network_interfaces_param = if !user_nic.nic_aws_resource.create_network_interface
      # NICs we don't create ourselves have AWS create the primary network interface at
      # launch and assign it a public IP, which is released automatically when
      # the instance terminates.
      [
        {
          device_index: 0,
          subnet_id: user_nic.nic_aws_resource.subnet_id,
          private_ip_address: user_nic.private_ipv4&.network&.to_s,
          groups: [user_nic.private_subnet.private_subnet_aws_resource.user_security_group_id],
          associate_public_ip_address: true,
          ipv_6_address_count: 1,
          delete_on_termination: true,
        }.compact,
      ]
    elsif use_separate_management_nic
      [
        {network_interface_id: vm.management_nic.nic_aws_resource.network_interface_id, device_index: 0},
        {network_interface_id: vm.user_nic.nic_aws_resource.network_interface_id, device_index: 1},
      ]
    else
      [{network_interface_id: vm.user_nic.nic_aws_resource.network_interface_id, device_index: 0}]
    end

    params = {
      image_id: vm.boot_image, # AMI ID
      instance_type: Option.aws_instance_type_name(vm.family, vm.vcpus),
      block_device_mappings: [
        {
          device_name: "/dev/sda1",
          ebs: {
            encrypted: true,
            delete_on_termination: true,
            iops: 3000,
            volume_size: vm.vm_storage_volumes_dataset.where(:boot).get(:size_gib),
            volume_type: "gp3",
            throughput: 125,
          },
        },
      ],
      network_interfaces: network_interfaces_param,
      private_dns_name_options: {
        hostname_type: "ip-name",
        enable_resource_name_dns_a_record: false,
        enable_resource_name_dns_aaaa_record: false,
      },
      metadata_options: {http_tokens: "required"},
      min_count: 1,
      max_count: 1,
      user_data: Base64.encode64(user_data.gsub(/^(\s*# .*)?\n/, "")),
      tag_specifications: Util.aws_tag_specifications("instance", vm.name) + Util.aws_tag_specifications("volume", vm.name),
      client_token:,
      instance_market_options:,
    }
    params[:iam_instance_profile] = {name: instance_profile_name} unless is_runner?
    params[:cpu_options] = {nested_virtualization: "enabled"} if nested_virtualization
    begin
      instance_response = client.run_instances(params)
    rescue Aws::EC2::Errors::InvalidParameterValue => e
      nap 1 if e.message.include?("Invalid IAM Instance Profile name")
      raise
    rescue Aws::EC2::Errors::InsufficientInstanceCapacity => e
      if is_runner? && (runner = GithubRunner[vm_id: vm.id])
        next_family = if (families = alternative_families)
          index = families.index(vm.family) || -1
          families[index + 1]
        end
        Clog.emit("insufficient instance capacity", {insufficient_instance_capacity: {vm:, next_family:, message: e.message}})
        if next_family
          vm.update(family: next_family)
          nap 0
        end
        runner.provision_spare_runner
        runner.incr_destroy
        nap 60
      end

      retry_in_different_az(e, :transient)
    rescue Aws::EC2::Errors::Unsupported => e
      retry_in_different_az(e, :unsupported)
    end
    instance = instance_response.instances.first
    instance_id = instance.instance_id
    subnet_id = instance.network_interfaces.first.subnet_id
    subnet_response = client.describe_subnets(subnet_ids: [subnet_id])
    az_id = subnet_response.subnets.first.availability_zone_id
    ipv4_dns_name = instance.public_dns_name

    unless user_nic.nic_aws_resource.create_network_interface
      network_interface = instance.network_interfaces.first
      private_ipv4 = network_interface.private_ip_address
      # AWS never assigns an address a live interface uses, so the nic holding
      # this one lost its interface. Free the address for this instance.
      if (nic = stale_nic(private_ipv4))
        Clog.emit("private ipv4 is held by a stale nic", {private_ipv4_stale: {vm:, private_ipv4:, nic: nic.ubid, nic_vm_id: nic.vm_id}})
        nic.update(private_ipv4: nil)
      end
      user_nic.update(private_ipv4:)
      user_nic.nic_aws_resource.update(network_interface_id: network_interface.network_interface_id)
    end

    AwsInstance.create_with_id(vm, instance_id:, az_id:, ipv4_dns_name:, iam_role: role_name)

    hop_wait_instance_created
  end

  label def wait_old_nic_deleted
    nap 1 if vm.nics.any?
    # Combine permanent (unsupported_azs) and transient (exclude_availability_zones)
    # exclusions when creating the replacement NIC in a different AZ.
    all_excluded_azs = ((unsupported_azs || []) + (exclude_availability_zones || [])).uniq
    availability_zone = Prog::Vnet::NicNexus.select_aws_subnet(PrivateSubnet[private_subnet_id], nil, all_excluded_azs).az_suffix if use_separate_management_nic
    user_nic = Prog::Vnet::NicNexus.assemble(private_subnet_id, name: vm.name + "-nic", exclude_availability_zones: all_excluded_azs, availability_zone:, use_eip: use_eip != false, create_network_interface: create_network_interface != false).subject
    user_nic.update(vm_id: vm.id)
    if use_separate_management_nic
      management_nic = Prog::Vnet::NicNexus.assemble(private_subnet_id, name: vm.name + "-mgmt-nic", exclude_availability_zones: all_excluded_azs, availability_zone:, is_management: true, use_eip: !postgres_aws_ssh_ipv6?).subject
      management_nic.update(vm_id: vm.id)
    end
    hop_wait_nic_recreated
  end

  label def wait_nic_recreated
    nap 1 unless vm.nics.all? { it.strand.label == "wait" }
    hop_create_instance
  end

  label def wait_instance_created
    instance_response = describe_instance
    state = instance_response&.dig(:state, :name)

    handle_terminated_runner_instance(instance_response) if state == "terminated" && is_runner?

    nap 1 unless state == "running"

    user_nic_response = instance_response.network_interfaces.find { it.network_interface_id == user_nic.nic_aws_resource.network_interface_id }
    public_ipv4 = user_nic_response.association.public_ip
    public_ipv6 = user_nic_response.ipv_6_addresses.first.ipv_6_address
    ssh_host = if use_separate_management_nic
      aws_instance.update(ipv4_dns_name: user_nic_response.association.public_dns_name)

      mgmt_nic_response = instance_response.network_interfaces.find { it.attachment.device_index == 0 }
      if postgres_aws_ssh_ipv6?
        mgmt_nic_response.ipv_6_addresses.first.ipv_6_address
      else
        mgmt_nic_response.association.public_ip
      end
    else
      public_ipv4
    end
    AssignedVmAddress.create(dst_vm_id: vm.id, ip: public_ipv4)
    vm.sshable&.update(host: ssh_host)
    vm.update(cores: vm.vcpus / 2, allocated_at: Time.now, ephemeral_net6: public_ipv6)
    wakeup_waiting_strand("allocated_waiting_strand_id")

    Semaphore.incr(vm.id, :update_firewall_rules, wake: false)
    nap_hop(6, :wait_sshable)
  end

  label def wait_sshable
    unless ssh_port_open
      addr = use_separate_management_nic ? vm.sshable.host : vm.ip4
      hop_create_billing_record unless addr

      begin
        Socket.tcp(addr.to_s, 22, connect_timeout: 0.5) {}
      rescue SystemCallError
        recover_terminated_runner_instance if is_runner?
        nap 1
      end
    end

    # An open port is not enough: cloud-init installs the key after sshd starts.
    if (sshable = vm.sshable)
      begin
        sshable.cmd("true", timeout: 5)
      rescue Net::SSH::AuthenticationFailed, Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS
        # The port answered, so the next tick can go straight to ssh.
        self.ssh_port_open = true
        recover_terminated_runner_instance if is_runner?
        nap 1
      end
    end

    hop_create_billing_record
  end

  label def create_billing_record
    vm.update(display_state: "running", provisioned_at: Time.now)

    Clog.emit("vm provisioned", [vm, {provision: {vm_ubid: vm.ubid, instance_id: vm.aws_instance.instance_id, **vm.observe_provisioned("aws")}}])

    project = vm.project
    hop_wait_and_wakeup_waiting_strand unless project.billable

    BillingRecord.create(
      project_id: project.id,
      resource_id: vm.id,
      resource_name: vm.name,
      billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name)["id"],
      amount: vm.vcpus,
    )

    hop_wait_and_wakeup_waiting_strand
  end

  label def wait
    when_update_firewall_rules_set? do
      register_deadline("wait", 5 * 60, message: "update firewall rules")
      hop_update_firewall_rules
    end

    nap 6 * 60 * 60
  end

  label def update_firewall_rules
    decr_update_firewall_rules
    hop_push :wait, vm.update_firewall_rules_prog, label: :update_firewall_rules
  end

  label def prevent_destroy
    register_deadline("destroy", 24 * 60 * 60, message: "finish destroying")
    nap 30
  end

  label def destroy
    decr_destroy

    when_prevent_destroy_set? do
      Clog.emit("Destroy prevented by the semaphore")
      hop_prevent_destroy
    end

    vm.update(display_state: "deleting")

    if aws_instance
      begin
        client.terminate_instances(instance_ids: [aws_instance.instance_id])
      rescue Aws::EC2::Errors::InvalidInstanceIDNotFound
      end

      aws_instance.destroy
    else
      reservations = client.describe_instances(filters: [{name: "client-token", values: [client_token]}]).reservations
      if (instance = reservations.flat_map(&:instances).first)
        client.terminate_instances(instance_ids: [instance.instance_id])
      end
    end

    if is_runner?
      final_clean_up
      pop "vm destroyed"
    end

    hop_cleanup_roles
  rescue Aws::EC2::Errors::RequestLimitExceeded => e
    Clog.emit("AWS throttled instance termination", {aws_throttled_instance_termination: {vm: vm.ubid, location: vm.location.name, error_message: e.message}})
    register_deadline(nil, 10 * 60, allow_extension: 60 * 60, message: "finish destroying")
    nap rand(30..90)
  end

  label def cleanup_roles
    ignore_invalid_entity do
      iam_client.remove_role_from_instance_profile({instance_profile_name:, role_name:})
    end
    ignore_invalid_entity do
      iam_client.delete_instance_profile({instance_profile_name:})
    end

    if cloudwatch_policy
      ignore_invalid_entity do
        iam_client.detach_role_policy({role_name:, policy_arn: cloudwatch_policy.arn})
      end

      ignore_invalid_entity do
        iam_client.delete_policy({policy_arn: cloudwatch_policy.arn})
      end
    end

    if Config.aws_postgres_iam_access
      ignore_invalid_entity do
        iam_client.list_attached_role_policies(role_name:).attached_policies.each do |policy|
          ignore_invalid_entity do
            iam_client.detach_role_policy(role_name:, policy_arn: policy.policy_arn)
          end
        end
      end
    end

    # Inline policies block delete_role, so drop them before deleting the role.
    ignore_invalid_entity do
      iam_client.list_role_policies(role_name:).policy_names.each do |policy_name|
        ignore_invalid_entity do
          iam_client.delete_role_policy(role_name:, policy_name:)
        end
      end
    end

    ignore_invalid_entity do
      iam_client.delete_role({role_name:})
    end

    final_clean_up
    pop "vm destroyed"
  end

  def final_clean_up
    vm.nics.each do |nic|
      nic.update(vm_id: nil)
      nic.incr_destroy
    end
    vm.destroy
  end

  def user_nic
    @user_nic ||= vm.user_nic
  end

  def stale_nic(private_ipv4)
    user_nic.private_subnet.nics_dataset
      .exclude(Sequel[:nic][:id] => user_nic.id)
      .association_join(:nic_aws_resource)
      .where(Sequel[:nic_aws_resource][:create_network_interface] => false)
      .select_all(:nic)
      .first(Sequel[:nic][:private_ipv4] => private_ipv4)
  end

  def describe_instance
    client.describe_instances({filters: [{name: "instance-id", values: [aws_instance.instance_id]}, {name: "tag:Ubicloud", values: [Config.provider_resource_tag_value]}]}).reservations.first&.instances&.first
  end

  def recover_terminated_runner_instance
    now = Time.now
    return if instance_checked_at && now - Time.new(instance_checked_at) < 60

    self.instance_checked_at = now.to_s
    instance_response = describe_instance
    handle_terminated_runner_instance(instance_response) if instance_response.nil? || instance_response.dig(:state, :name) == "terminated"
  end

  def handle_terminated_runner_instance(instance_response)
    return unless (runner = GithubRunner[vm_id: vm.id])

    state_reason = instance_response&.dig(:state_reason, :code)
    message = instance_response&.dig(:state_reason, :message)
    if state_reason == "Server.InternalError"
      Clog.emit("aws internal error on launch", {aws_internal_error_on_launch: {vm:, message:}})
    else
      Clog.emit("aws runner instance terminated", {aws_runner_instance_terminated: {vm:, state_reason:, message:}})
    end
    runner.provision_spare_runner
    runner.incr_destroy
    nap 60 * 60
  end

  def postgres_aws_ssh_ipv6?
    subnet = PrivateSubnet[private_subnet_id]
    subnet.project.get_ff_postgres_aws_ssh_ipv6 && subnet.dedicated_mgmt_security_group?
  end

  def client
    @client ||= vm.location.location_credential_aws.client
  end

  def client_token
    "#{vm.id}-#{vm.family}"
  end

  def iam_client
    @iam_client ||= vm.location.location_credential_aws.iam_client
  end

  def cloudwatch_policy
    @cloudwatch_policy ||= begin
      marker = nil
      found_policy = nil
      loop do
        response = iam_client.list_policies(scope: "Local", marker:, max_items: 100)
        policy = response.policies.find { |p| p.policy_name == policy_name }
        if policy
          found_policy = policy
          break
        end

        break unless response.is_truncated
        marker = response.marker
      end
      found_policy
    end
  end

  def policy_name
    "#{vm.name}-cw-agent-policy"
  end

  def role_name
    vm.name
  end

  def instance_profile_name
    "#{vm.name}-instance-profile"
  end

  def is_runner?
    return @is_runner if defined?(@is_runner)
    @is_runner = vm.unix_user == "runneradmin"
  end

  # Two-tier AZ exclusion: unsupported_azs (permanent, from multi-AZ constraints
  # and Unsupported errors) and exclude_availability_zones (transient, InsufficientCapacity only).
  # All unsupported: try family fallback, else page + 1hr nap. All tried: try family fallback, else reset transient + 5min.
  def retry_in_different_az(e, az_failure_type)
    return retry_in_required_az(e) if required_availability_zone

    unsupported_azs = self.unsupported_azs || []
    exclude_availability_zones = self.exclude_availability_zones || []
    current_az = user_nic.nic_aws_resource.subnet_az

    unless [:unsupported, :transient].include?(az_failure_type)
      fail "unexpected az_failure_type: #{az_failure_type}"
    end
    if az_failure_type == :unsupported
      unsupported_azs = (unsupported_azs + [current_az]).uniq
    else
      exclude_availability_zones = (exclude_availability_zones + [current_az]).uniq
    end

    total_azs = user_nic.private_subnet.private_subnet_aws_resource.aws_subnets.count
    all_tried = (unsupported_azs + exclude_availability_zones).uniq.size >= total_azs

    if all_tried && try_postgres_family_fallback
      self.unsupported_azs = []
      self.exclude_availability_zones = []
      nap 0
    end

    if all_tried && unsupported_azs.size >= total_azs
      Clog.emit("all azs unsupported for instance type", {retry_different_az_unsupported: {vm:, error: e.class.name, message: e.message, unsupported_azs:}})
      Prog::PageNexus.assemble("#{vm.name} instance type unsupported in all AZs", ["InstanceTypeUnsupported", vm.id], vm.ubid, resource_id: vm.id)
      self.unsupported_azs = unsupported_azs
      self.exclude_availability_zones = []
      nap 60 * 60
    elsif all_tried
      Clog.emit("resetting transient az exclusions", {retry_different_az_reset: {vm:, error: e.class.name, message: e.message, unsupported_azs:, exclude_availability_zones:}})
      self.unsupported_azs = unsupported_azs
      self.exclude_availability_zones = []
      nap 5 * 60
    else
      Clog.emit("retrying in different az", {retry_different_az: {vm:, error: e.class.name, message: e.message, unsupported_azs:, exclude_availability_zones:}})
      self.unsupported_azs = unsupported_azs
      self.exclude_availability_zones = exclude_availability_zones
      vm.nics.each(&:incr_destroy)
      hop_wait_old_nic_deleted
    end
  end

  def retry_in_required_az(e)
    Clog.emit("retrying in required az", {retry_required_az: {vm:, error: e.class.name, message: e.message, availability_zone: required_availability_zone}})
    try_postgres_family_fallback
    nap 60
  end

  def try_postgres_family_fallback
    ps = PostgresServer[vm_id: vm.id]
    return false unless ps&.fallback_eligible?

    candidates = Option.postgres_fallback_candidates(vm.family)
    return false if candidates.empty?

    option_tree, parents = PostgresResource.generate_postgres_options(ps.resource.project, location: ps.resource.location)
    allowed_families = OptionTreeGenerator.generate_allowed_options("family", option_tree, parents).map { it["family"] }.uniq

    next_family = candidates.find { |f| allowed_families.include?(f) }
    return false unless next_family

    Clog.emit("postgres az exhausted, trying fallback family", {postgres_family_fallback: {vm:, from: vm.family, to: next_family}})
    DB.transaction do
      vm.update(family: next_family)
      ps.incr_ignore_instance_size_mismatch unless ps.ignore_instance_size_mismatch_set?
    end
    true
  end

  def ignore_invalid_entity
    yield
  rescue Aws::IAM::Errors::InvalidInstanceProfileName,
    Aws::IAM::Errors::InvalidRoleName,
    Aws::IAM::Errors::NoSuchEntity,
    Aws::IAM::Errors::EntityAlreadyExists => e
    Clog.emit("ID not found or already exists for aws instance", {ignored_aws_instance_failure: Util.exception_to_hash(e, backtrace: nil)})
  end

  def dual_nic_netplan_script(mgmt_nar, user_nar)
    nis = client.describe_network_interfaces(network_interface_ids: [mgmt_nar.network_interface_id, user_nar.network_interface_id])
      .network_interfaces.to_h { [it.network_interface_id, it] }

    guardduty_ips = if vm.project.get_ff_aws_cloudwatch_logs
      endpoint = client.describe_vpc_endpoints(filters: [
        {name: "vpc-id", values: [vm.user_nic.private_subnet.private_subnet_aws_resource.vpc_id]},
        {name: "service-name", values: ["com.amazonaws.#{vm.location.name}.guardduty-data"]},
      ]).vpc_endpoints.first
      client.describe_network_interfaces(network_interface_ids: endpoint.network_interface_ids).network_interfaces.map(&:private_ip_address)
    else
      [].freeze
    end

    subnet6 = if postgres_aws_ssh_ipv6?
      fail "AWS subnet #{user_nar.aws_subnet.id} is missing ipv6_cidr" if user_nar.aws_subnet.ipv6_cidr.to_s.empty?
      NetAddr::IPv6Net.parse(user_nar.aws_subnet.ipv6_cidr.to_s)
    end

    netplan = AwsDualNicNetplan.new(
      mgmt: nis[mgmt_nar.network_interface_id],
      user: nis[user_nar.network_interface_id],
      subnet: NetAddr::IPv4Net.parse(user_nar.aws_subnet.ipv4_cidr.to_s),
      guardduty_ips:,
      subnet6:,
    )
    <<~SCRIPT
      set -e
      echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
      rm -f /etc/netplan/50-cloud-init.yaml
      echo #{NetSsh.command(":yaml", yaml: netplan.to_yaml.chomp)} > /etc/netplan/61-ubicloud.yaml
      chmod 600 /etc/netplan/61-ubicloud.yaml
      #{NETWORKD_DROPINS if netplan.networkd_dropin?}
      netplan apply
    SCRIPT
  end
end

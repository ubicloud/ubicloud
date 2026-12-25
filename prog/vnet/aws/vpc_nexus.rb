# frozen_string_literal: true

require "aws-sdk-ec2"
class Prog::Vnet::Aws::VpcNexus < Prog::Base
  subject_is :private_subnet

  # These labels call the AWS API, so they run outside a transaction. Their
  # database writes go in start_transaction.
  def transaction_around_run?
    case strand.label
    when "start", "wait_vpc_created", "create_route_table", "create_az_subnets", "associate_az_route_tables", "create_guardduty_endpoint"
      false
    else
      true
    end
  end

  label def start
    vpc_id = private_subnet_aws_resource.vpc_id || owned_vpc_id || client.create_vpc({
      cidr_block: private_subnet.net4.to_s,
      amazon_provided_ipv_6_cidr_block: true,
      tag_specifications: Util.aws_tag_specifications("vpc", private_subnet.name, owner_tag),
    }).vpc.vpc_id

    start_transaction do
      register_deadline("wait", 10 * 60, message: "finish setup")
      private_subnet_aws_resource.update(vpc_id:)
      hop_wait_vpc_created
    end
  end

  label def wait_vpc_created
    vpc = client.describe_vpcs({filters: [{name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]}]}).vpcs[0]

    nap 1 unless vpc.state == "available"

    client.modify_vpc_attribute({
      vpc_id: vpc.vpc_id,
      enable_dns_hostnames: {value: true},
    })

    sg_types = private_subnet.nics.any?(&:is_management) ? ["user", "mgmt"] : ["user"]
    user_security_group_id, mgmt_security_group_id = sg_types.map do |sg_type|
      client.create_security_group({
        group_name: "aws-#{location.name}-#{private_subnet.ubid}-#{sg_type}",
        description: "#{sg_type.capitalize} security group for aws-#{location.name}-#{private_subnet.ubid}",
        vpc_id: private_subnet_aws_resource.vpc_id,
        tag_specifications: Util.aws_tag_specifications("security-group", private_subnet.name),
      }).group_id
    rescue Aws::EC2::Errors::InvalidGroupDuplicate
      client.describe_security_groups({filters: [{name: "group-name", values: ["aws-#{location.name}-#{private_subnet.ubid}-#{sg_type}"]}]}).security_groups[0].group_id
    end
    mgmt_security_group_id ||= user_security_group_id

    private_subnet.firewalls(eager: :firewall_rules).flat_map(&:firewall_rules).each do |firewall_rule|
      next if firewall_rule.ip6?
      allow_ingress(user_security_group_id, firewall_rule.port_range.first, firewall_rule.port_range.last - 1, firewall_rule.cidr.to_s)
    end

    Config.control_plane_outbound_cidrs.each do |cidr|
      allow_ingress(mgmt_security_group_id, 22, 22, cidr)
    end
    allow_ingress(mgmt_security_group_id, 443, 443, private_subnet.net4.to_s) if private_subnet.project.get_ff_aws_cloudwatch_logs

    # The VPC's auto-created default security group can't be deleted, so
    # strip its rules to make it inert. It may not be visible yet due to
    # EC2's eventual consistency.
    default_sg = client.describe_security_groups({filters: [
      {name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]},
      {name: "group-name", values: ["default"]},
    ]}).security_groups.first
    if default_sg
      unless default_sg.ip_permissions.empty?
        client.revoke_security_group_ingress({group_id: default_sg.group_id, ip_permissions: default_sg.ip_permissions.map(&:to_h)})
      end
      unless default_sg.ip_permissions_egress.empty?
        client.revoke_security_group_egress({group_id: default_sg.group_id, ip_permissions: default_sg.ip_permissions_egress.map(&:to_h)})
      end
    end

    start_transaction do
      private_subnet_aws_resource.update(user_security_group_id:, mgmt_security_group_id:)
      nap 1 unless default_sg
      hop_create_route_table
    end
  end

  label def create_route_table
    route_table_response = client.describe_route_tables({filters: [{name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]}]})
    route_table_id = route_table_response.route_tables[0].route_table_id
    internet_gateway = owned_internet_gateway

    if internet_gateway.nil?
      internet_gateway_id = client.create_internet_gateway({
        tag_specifications: Util.aws_tag_specifications("internet-gateway", private_subnet.name, owner_tag),
      }).internet_gateway.internet_gateway_id
      client.attach_internet_gateway({internet_gateway_id:, vpc_id: private_subnet_aws_resource.vpc_id})
    else
      internet_gateway_id = internet_gateway.internet_gateway_id
      if internet_gateway.attachments.empty?
        client.attach_internet_gateway({internet_gateway_id:, vpc_id: private_subnet_aws_resource.vpc_id})
      end
    end

    begin
      client.create_route({
        route_table_id:,
        destination_ipv_6_cidr_block: "::/0",
        gateway_id: internet_gateway_id,
      })

      client.create_route({
        route_table_id:,
        destination_cidr_block: "0.0.0.0/0",
        gateway_id: internet_gateway_id,
      })
    rescue Aws::EC2::Errors::RouteAlreadyExists
    end

    start_transaction do
      private_subnet_aws_resource.update(route_table_id:, internet_gateway_id:)
      hop_create_az_subnets
    end
  end

  label def create_az_subnets
    vpc = client.describe_vpcs({filters: [{name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]}]}).vpcs[0]
    vpc_ipv6 = NetAddr::IPv6Net.parse(vpc.ipv_6_cidr_block_association_set[0].ipv_6_cidr_block)

    # AwsSubnet records were pre-created in SubnetNexus.assemble with IPv4 CIDRs
    # Now create the actual AWS subnets and update records with subnet_id and IPv6
    private_subnet_aws_resource.aws_subnets.each_with_index do |aws_subnet, idx|
      subnet = if aws_subnet.subnet_id
        client.describe_subnets({filters: [{name: "subnet-id", values: [aws_subnet.subnet_id]}]}).subnets[0]
      else
        az_name = location.name + aws_subnet.location_az.az
        ipv6_cidr = vpc_ipv6.nth_subnet(64, idx)

        begin
          client.create_subnet({
            vpc_id: private_subnet_aws_resource.vpc_id,
            cidr_block: aws_subnet.ipv4_cidr.to_s,
            ipv_6_cidr_block: ipv6_cidr.to_s,
            availability_zone: az_name,
            tag_specifications: Util.aws_tag_specifications("subnet", "#{private_subnet.name}-#{aws_subnet.location_az.az}"),
          }).subnet
        rescue Aws::EC2::Errors::InvalidSubnetConflict
          # Subnet was probably created in a previous attempt but database
          # wasn't updated. Find the existing subnet by AZ and CIDR.
          existing = client.describe_subnets({filters: [
            {name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]},
            {name: "availability-zone", values: [az_name]},
            {name: "cidr-block", values: [aws_subnet.ipv4_cidr.to_s]},
          ]}).subnets.first
          existing || fail("Subnet conflict but no matching subnet found for #{az_name}")
        end
      end

      aws_subnet.set(subnet_id: subnet.subnet_id, ipv6_cidr: subnet.ipv_6_cidr_block_association_set.first.ipv_6_cidr_block)
      client.modify_subnet_attribute({
        subnet_id: subnet.subnet_id,
        assign_ipv_6_address_on_creation: {value: true},
      })
    end

    start_transaction do
      private_subnet_aws_resource.aws_subnets.each(&:save_changes)
      hop_associate_az_route_tables
    end
  end

  label def associate_az_route_tables
    private_subnet_aws_resource.aws_subnets.each do |aws_subnet|
      client.associate_route_table({
        route_table_id: private_subnet_aws_resource.route_table_id,
        subnet_id: aws_subnet.subnet_id,
      })
    rescue Aws::EC2::Errors::ResourceAlreadyAssociated
    end

    hop_create_guardduty_endpoint
  end

  label def create_guardduty_endpoint
    hop_wait unless private_subnet.project.get_ff_aws_cloudwatch_logs

    unless guardduty_endpoint
      client.create_vpc_endpoint({
        vpc_endpoint_type: "Interface",
        vpc_id: private_subnet_aws_resource.vpc_id,
        service_name: guardduty_service_name,
        subnet_ids: private_subnet_aws_resource.aws_subnets.map(&:subnet_id),
        security_group_ids: [private_subnet_aws_resource.mgmt_security_group_id],
        private_dns_enabled: true,
        tag_specifications: Util.aws_tag_specifications("vpc-endpoint", private_subnet.name),
        client_token: private_subnet.id,
      })
    end

    hop_wait
  end

  label def wait
    when_update_firewall_rules_set? do
      private_subnet.vms.each(&:incr_update_firewall_rules)
      decr_update_firewall_rules
    end

    nap 60 * 60 * 24 * 365
  end

  label def destroy
    if private_subnet.nics.any? { |n| !n.vm_id.nil? }
      register_deadline(nil, 10 * 60, allow_extension: true, message: "finish destroying") if private_subnet.nics.any? { |n| n.vm&.prevent_destroy_set? }

      Clog.emit("Cannot destroy subnet with active nics, first clean up the attached resources", private_subnet)

      nap 5
    end

    # Private link services keep NLB interfaces in the AZ subnets and use the
    # security groups, so they go first. The delete route refuses a subnet
    # that has services; this covers the internal path
    # (PrivateSubnet#incr_destroy_if_only_used_internally).
    pls_ds = private_subnet.private_link_services_dataset
    unless pls_ds.empty?
      Semaphore.incr(pls_ds.exclude(id: Semaphore.where(name: ["destroy", "destroying"]).select(:strand_id)).select(:id), "destroy")
      Clog.emit("Cannot destroy subnet with private link services, waiting for them to be destroyed", private_subnet)

      nap 5
    end

    peerings = private_subnet.vpc_peerings_dataset
    unless peerings.empty?
      VpcPeering.incr_destroy(peerings.not_deleting.select(:id))
      Clog.emit("Cannot destroy subnet with VPC peerings, waiting for them to be destroyed", private_subnet)
      nap 5
    end
    register_deadline(nil, 10 * 60, message: "finish destroying")
    decr_destroy
    private_subnet.nics.each(&:incr_destroy)
    private_subnet.remove_all_firewalls

    hop_finish unless private_subnet_aws_resource&.vpc_id

    if (endpoint = guardduty_endpoint)
      client.delete_vpc_endpoints({vpc_endpoint_ids: [endpoint.vpc_endpoint_id]})
    end

    security_groups = client.describe_security_groups({filters: [{name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]}]}).security_groups
    security_groups.each do |sg|
      next if sg.group_name == "default"

      ignore_invalid_id do
        client.delete_security_group({group_id: sg.group_id})
      end
    rescue Aws::EC2::Errors::DependencyViolation => e
      if e.message.include?("resource #{sg.group_id} has a dependent object")
        Clog.emit("Security group is in use", {security_group_in_use: {security_group_id: sg.group_id}})
        nap 5
      end
      raise e
    end

    hop_delete_internet_gateway
  end

  label def delete_internet_gateway
    ignore_invalid_id do
      client.detach_internet_gateway({internet_gateway_id: private_subnet_aws_resource.internet_gateway_id, vpc_id: private_subnet_aws_resource.vpc_id})
    end

    ignore_invalid_id do
      client.delete_internet_gateway({internet_gateway_id: private_subnet_aws_resource.internet_gateway_id})
    end
    hop_delete_az_subnets
  end

  label def delete_az_subnets
    # Delete AWS subnets tracked in our database
    private_subnet_aws_resource.aws_subnets.each do |aws_subnet|
      ignore_invalid_id do
        client.delete_subnet({subnet_id: aws_subnet.subnet_id})
      end
    end

    # AwsSubnet DB records are cleaned up via CASCADE when
    # private_subnet_aws_resource is destroyed in #finish
    hop_delete_vpc
  end

  label def delete_vpc
    hop_finish unless private_subnet_aws_resource.vpc_id

    begin
      client.delete_vpc({vpc_id: private_subnet_aws_resource.vpc_id})
    rescue Aws::EC2::Errors::DependencyViolation => e
      Clog.emit("VPC has dependencies, retrying subnet cleanup", {vpc_dependency: {vpc_id: private_subnet_aws_resource.vpc_id, error: e.message}})
      nap 5 if reject_inbound_peering_requests
      raise e
    rescue Aws::EC2::Errors::InvalidVpcIDNotFound
      # VPC already deleted
    end
    hop_finish
  end

  label def finish
    nap 5 unless private_subnet.nics.empty?
    private_subnet_aws_resource&.destroy
    private_subnet.destroy
    pop "vpc destroyed"
  end

  def ignore_invalid_id
    yield
  rescue ArgumentError,
    Aws::EC2::Errors::GatewayNotAttached,
    Aws::EC2::Errors::InvalidSubnetIDNotFound,
    Aws::EC2::Errors::InvalidGroupNotFound,
    Aws::EC2::Errors::InvalidNetworkInterfaceIDNotFound,
    Aws::EC2::Errors::InvalidInternetGatewayIDNotFound,
    Aws::EC2::Errors::InvalidVpcIDNotFound => e
    Clog.emit("ID not found for aws vpc", {ignored_aws_vpc_failure: Util.exception_to_hash(e, backtrace: nil)})
  end

  def location
    @location ||= private_subnet.location
  end

  def client
    @client ||= location.location_credential_aws.client
  end

  def allow_ingress(group_id, from_port, to_port, cidr)
    ranges = if cidr.include?(":")
      {ipv_6_ranges: [{cidr_ipv_6: cidr}]}
    else
      {ip_ranges: [{cidr_ip: cidr}]}
    end
    client.authorize_security_group_ingress({
      group_id:,
      ip_permissions: [{
        ip_protocol: "tcp",
        from_port:,
        to_port:,
        **ranges,
      }],
    })
  rescue Aws::EC2::Errors::InvalidPermissionDuplicate
  end

  def private_subnet_aws_resource
    @private_subnet_aws_resource ||= private_subnet.private_subnet_aws_resource
  end

  # A retry must re-find the VPC and internet gateway by this subnet's own
  # ubid, which is unique across tenants, never by the Name tag, which is not.
  OWNER_TAG_KEY = "ubicloud_private_subnet_id"

  def owner_tag
    {OWNER_TAG_KEY => private_subnet.ubid}
  end

  def owned_vpc_id
    client.describe_vpcs({filters: [{name: "tag:#{OWNER_TAG_KEY}", values: [private_subnet.ubid]}]}).vpcs.first&.vpc_id
  end

  def owned_internet_gateway
    filter = if private_subnet_aws_resource.internet_gateway_id
      {name: "internet-gateway-id", values: [private_subnet_aws_resource.internet_gateway_id]}
    else
      {name: "tag:#{OWNER_TAG_KEY}", values: [private_subnet.ubid]}
    end
    client.describe_internet_gateways({filters: [filter]}).internet_gateways.first
  end

  def guardduty_service_name
    "com.amazonaws.#{location.name}.guardduty-data"
  end

  def guardduty_endpoint
    client.describe_vpc_endpoints({filters: [
      {name: "vpc-id", values: [private_subnet_aws_resource.vpc_id]},
      {name: "service-name", values: [guardduty_service_name]},
    ]}).vpc_endpoints.first
  end

  def reject_inbound_peering_requests
    pending = client.describe_vpc_peering_connections({filters: [
      {name: "accepter-vpc-info.vpc-id", values: [private_subnet_aws_resource.vpc_id]},
      {name: "status-code", values: ["pending-acceptance"]},
    ]}).flat_map(&:vpc_peering_connections)
    pending.each do
      client.reject_vpc_peering_connection({vpc_peering_connection_id: it.vpc_peering_connection_id})
    rescue Aws::EC2::Errors::InvalidStateTransition
      nil
    end
    !pending.empty?
  end
end

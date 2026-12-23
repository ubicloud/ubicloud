# frozen_string_literal: true

require "aws-sdk-ec2"

class Prog::Vnet::Aws::NicNexus < Prog::Base
  subject_is :nic
  # create_network_interface? (not create_network_interface) so the frame
  # reader does not collide with the create_network_interface label below.
  frame_reader :aws_subnet_id, :use_eip, :create_network_interface?

  # These labels call the AWS API, so they run outside a transaction. Their
  # database writes go in start_transaction.
  def transaction_around_run?
    case strand.label
    when "create_network_interface", "assign_ipv6_address", "wait_network_interface_created", "allocate_eip", "attach_eip_network_interface"
      false
    else
      true
    end
  end

  label def start
    register_deadline("wait", 5 * 60, message: "finish setup")
    NicAwsResource.create_with_id(nic.id, use_eip: use_eip != false, create_network_interface: create_network_interface? != false)
    hop_create_subnet
  end

  label def create_subnet
    unless private_subnet.strand.label == "wait"
      register_deadline("wait", 5 * 60, allow_extension: true, message: "finish waiting for subnet")
      nap 2
    end

    # AwsSubnet was selected at assemble time and stored in frame
    aws_subnet = nic.private_subnet.private_subnet_aws_resource.aws_subnets_dataset.first(id: aws_subnet_id)
    fail "No available AWS subnet found" unless aws_subnet

    nic.nic_aws_resource.update(
      subnet_id: aws_subnet.subnet_id,
      subnet_az: aws_subnet.az_suffix,
      aws_subnet_id: aws_subnet.id,
    )

    # NICs we don't create ourselves have their network interface created by AWS at launch.
    hop_wait unless nic.nic_aws_resource.create_network_interface

    register_deadline("attach_eip_network_interface", 3 * 60, message: "finish creating network interface")
    hop_create_network_interface
  end

  label def create_network_interface
    begin
      ps_aws = private_subnet.private_subnet_aws_resource
      sg_id = nic.is_management ? ps_aws.mgmt_security_group_id : ps_aws.user_security_group_id
      network_interface_response = client.create_network_interface({
        subnet_id: nic.nic_aws_resource.subnet_id,
        private_ip_address: nic.private_ipv4.network.to_s,
        ipv_6_prefix_count: 1,
        groups: [sg_id],
        tag_specifications: Util.aws_tag_specifications("network-interface", nic.name),
        client_token: nic.id,
      })
      network_interface_id = network_interface_response.network_interface.network_interface_id
    rescue Aws::EC2::Errors::InvalidIPAddressInUse
      private_ip = nic.private_ipv4.network.to_s
      network_interface = client.describe_network_interfaces({
        filters: [
          {name: "subnet-id", values: [nic.nic_aws_resource.subnet_id]},
          {name: "addresses.private-ip-address", values: [private_ip]},
          {name: "tag:Name", values: [nic.name]},
        ],
      }).network_interfaces.first

      unless network_interface
        start_transaction do
          new_ip = Prog::Vnet::NicNexus.allocate_ipv4_from_aws_subnet(private_subnet, nic.nic_aws_resource.aws_subnet)
          Clog.emit("NIC private IP is taken by another network interface, reallocating", {nic_ip_reallocated: {nic: nic.ubid, from: private_ip, to: new_ip}})
          nic.update(private_ipv4: new_ip)
          nap 0
        end
      end

      nap 1 unless network_interface.status == "available"
      network_interface_id = network_interface.network_interface_id
    end

    # AWS by default rejects outgoing traffic if response is coming out of network interface
    # that is different from the one that received the request. When multiple network interfaces
    # are attached, we either need to disable source/dest check or add routing rules to ensure
    # response goes out of the same network interface. Disabling source/dest check is simpler and
    # safe because of our single-tenancy model.
    client.modify_network_interface_attribute(
      network_interface_id:,
      source_dest_check: {value: false},
    )

    start_transaction do
      nic.nic_aws_resource.update(network_interface_id:)
      hop_assign_ipv6_address
    end
  end

  label def assign_ipv6_address
    nap 1 unless (network_interface = get_network_interface)
    if network_interface.ipv_6_addresses.empty?
      client.assign_ipv_6_addresses({network_interface_id: nic.nic_aws_resource.network_interface_id, ipv_6_address_count: 1})
    end
    hop_wait_network_interface_created
  end

  label def wait_network_interface_created
    if get_network_interface.status == "available"
      hop_allocate_eip if nic.nic_aws_resource.use_eip

      # NICs without an EIP (e.g. mgmt reached over IPv6) skip EIP allocation.
      start_transaction do
        unregister_deadline("attach_eip_network_interface")
        hop_wait
      end
    end

    nap 1
  end

  label def allocate_eip
    eip_response = client.describe_addresses({filters: [{name: "tag:Name", values: [nic.nic_aws_resource.network_interface_id]}]})
    eip_allocation_id = if eip_response.addresses.empty?
      client.allocate_address(tag_specifications: Util.aws_tag_specifications("elastic-ip", nic.nic_aws_resource.network_interface_id)).allocation_id
    else
      eip_response.addresses[0].allocation_id
    end

    start_transaction do
      nic.nic_aws_resource.update(eip_allocation_id:)
      hop_attach_eip_network_interface
    end
  end

  label def attach_eip_network_interface
    eip_response = client.describe_addresses({filters: [{name: "allocation-id", values: [nic.nic_aws_resource.eip_allocation_id]}]})
    nap(1) unless (address = eip_response.addresses.first)
    unless address.network_interface_id
      client.associate_address({allocation_id: nic.nic_aws_resource.eip_allocation_id, network_interface_id: nic.nic_aws_resource.network_interface_id})
    end
    hop_wait
  end

  label def wait
    nap 1000000000
  end

  label def destroy
    register_deadline(nil, 10 * 60, message: "finish destroying")
    hop_destroy_entities unless nic.nic_aws_resource

    # NICs we didn't create ourselves are deleted by AWS on instance termination.
    hop_destroy_entities unless nic.nic_aws_resource.create_network_interface

    begin
      ignore_invalid_nic do
        client.delete_network_interface({network_interface_id: nic.nic_aws_resource.network_interface_id})
      end
    rescue Aws::EC2::Errors::InvalidParameterValue => e
      if e.message.include?("Network interface '#{nic.nic_aws_resource.network_interface_id}' is currently in use.")
        Clog.emit("Network interface is in use", {network_interface_in_use: {network_interface_id: nic.nic_aws_resource.network_interface_id}})
        nap 5
      end
      raise e
    end
    hop_release_eip
  end

  label def release_eip
    ignore_invalid_nic do
      allocation_id = nic.nic_aws_resource&.eip_allocation_id
      client.release_address({allocation_id:}) if allocation_id
    end
    hop_destroy_entities
  end

  label def destroy_entities
    nic&.nic_aws_resource&.destroy
    nic&.destroy
    pop "nic deleted"
  end

  def client
    @client ||= private_subnet.location.location_credential_aws.client
  end

  def private_subnet
    @private_subnet ||= nic.private_subnet
  end

  def get_network_interface
    client.describe_network_interfaces({filters: [{name: "network-interface-id", values: [nic.nic_aws_resource.network_interface_id]}]}).network_interfaces[0]
  end

  private

  def ignore_invalid_nic
    yield
  rescue ArgumentError,
    Aws::EC2::Errors::InvalidNetworkInterfaceIDNotFound,
    Aws::EC2::Errors::InvalidAllocationIDNotFound,
    Aws::EC2::Errors::InvalidAddressIDNotFound,
    Aws::EC2::Errors::InvalidSubnetIDNotFound => e
    Clog.emit("ID not found for aws nic", {ignored_aws_nic_failure: Util.exception_to_hash(e, backtrace: nil)})
  end
end

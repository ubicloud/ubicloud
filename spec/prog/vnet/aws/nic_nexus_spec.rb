# frozen_string_literal: true

RSpec.describe Prog::Vnet::Aws::NicNexus do
  subject(:nx) {
    described_class.new(st)
  }

  let(:st) {
    Strand.create(prog: "Vnet::Aws::NicNexus", stack: [{"subject_id" => nic.id}], label: "start")
  }

  let(:nic) {
    prj = Project.create(name: "test-prj")
    loc = Location.create(name: "us-west-2", provider: "aws", project_id: prj.id, display_name: "aws-us-west-2", ui_name: "AWS US East 1", visible: true)
    LocationCredentialAws.create_with_id(loc.id, access_key: "test-access-key", secret_key: "test-secret-key")
    az_a = LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    ps = Prog::Vnet::SubnetNexus.assemble(prj.id, name: "test-ps", location_id: loc.id).subject
    ps.strand.update(label: "wait")
    # SubnetNexus.assemble creates PrivateSubnetAwsResource and AwsSubnet records
    # Update them with the test values
    ps.private_subnet_aws_resource.update(user_security_group_id: "sg-0123456789abcdefg", mgmt_security_group_id: "sg-0123456789abcdefg", vpc_id: "vpc-0123456789abcdefg")
    aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: ps.private_subnet_aws_resource.id, location_aws_az_id: az_a.id).first
    aws_subnet.update(subnet_id: "subnet-0123456789abcdefg", ipv6_cidr: "2600:1f14:1000::/64")
    nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "test-nic").subject
    NicAwsResource.create_with_id(nic.id, subnet_id: "subnet-0123456789abcdefg", subnet_az: "us-west-2a")
    nic
  }

  let(:client) {
    Aws::EC2::Client.new(stub_responses: true)
  }

  before do
    allow(nx).to receive(:nic).and_return(nic)
    allow(Aws::EC2::Client).to receive(:new).with(credentials: anything, region: "us-west-2", retry_limit: 3).and_return(client)
  end

  describe "#transaction_around_run?" do
    it "is false only for the creation labels that call the AWS API" do
      labels = described_class.labels.map(&:to_s).reject do
        nx.strand.label = it
        nx.transaction_around_run?
      end
      expect(labels).to eq(%w[create_network_interface assign_ipv6_address wait_network_interface_created allocate_eip attach_eip_network_interface])
    end
  end

  describe "#start" do
    it "creates a nic aws resource that uses an eip by default" do
      NicAwsResource[nic.id].destroy
      expect { nx.start }.to hop("create_subnet")
      expect(NicAwsResource[nic.id]).to have_attributes(use_eip: true)
    end

    it "creates a nic aws resource without an eip when the frame says so" do
      NicAwsResource[nic.id].destroy
      expect(nx).to receive(:frame).and_return({"use_eip" => false}).at_least(:once)
      expect { nx.start }.to hop("create_subnet")
      expect(NicAwsResource[nic.id]).to have_attributes(use_eip: false)
    end
  end

  describe "#create_subnet" do
    it "naps if subnet is not ready" do
      nic.private_subnet.strand.update(label: "create_aws_vpc")
      expect { nx.create_subnet }.to nap(2)
    end

    it "uses aws_subnet_id from frame and hops to create_network_interface" do
      aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: nic.private_subnet.private_subnet_aws_resource.id).first
      expect(nx).to receive(:frame).and_return({"aws_subnet_id" => aws_subnet.id}).at_least(:once)
      expect(nic.nic_aws_resource).to receive(:update).with(subnet_id: aws_subnet.subnet_id, subnet_az: aws_subnet.az_suffix, aws_subnet_id: aws_subnet.id)
      expect { nx.create_subnet }.to hop("create_network_interface")
    end

    it "fails if aws_subnet_id from frame is not found" do
      expect(nx).to receive(:frame).and_return({"aws_subnet_id" => "00000000-0000-0000-0000-000000000000"}).at_least(:once)
      expect { nx.create_subnet }.to raise_error("No available AWS subnet found")
    end

    it "hops to wait when not creating the network interface, letting AWS create it at launch" do
      aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: nic.private_subnet.private_subnet_aws_resource.id).first
      expect(nx).to receive(:frame).and_return({"aws_subnet_id" => aws_subnet.id}).at_least(:once)
      nic.nic_aws_resource.update(create_network_interface: false)
      expect { nx.create_subnet }.to hop("wait")
    end
  end

  describe "#create_network_interface" do
    it "creates a network interface" do
      client.stub_responses(:create_network_interface, network_interface: {network_interface_id: "eni-0123456789abcdefg", ipv_6_addresses: []})
      expect(client).to receive(:create_network_interface).with({subnet_id: "subnet-0123456789abcdefg", private_ip_address: nic.private_ipv4.network.to_s, ipv_6_prefix_count: 1, groups: ["sg-0123456789abcdefg"], tag_specifications: Util.aws_tag_specifications("network-interface", nic.name), client_token: nic.id}).and_call_original
      expect { nx.create_network_interface }.to hop("assign_ipv6_address")
    end

    it "uses the mgmt security group for management nics" do
      nic.update(is_management: true)
      nic.private_subnet.private_subnet_aws_resource.update(mgmt_security_group_id: "sg-mgmt")
      client.stub_responses(:create_network_interface, network_interface: {network_interface_id: "eni-0123456789abcdefg", ipv_6_addresses: []})
      expect(client).to receive(:create_network_interface).with(hash_including(groups: ["sg-mgmt"])).and_call_original
      expect { nx.create_network_interface }.to hop("assign_ipv6_address")
    end

    it "finds existing network interface when IP is already in use" do
      expect(client).to receive(:create_network_interface).and_raise(Aws::EC2::Errors::InvalidIPAddressInUse.new(nil, "The IP address '10.0.0.1' is already in use."))
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{network_interface_id: "eni-existing123", status: "available"}])
      expect(client).to receive(:describe_network_interfaces).with({
        filters: [
          {name: "subnet-id", values: [nic.nic_aws_resource.subnet_id]},
          {name: "addresses.private-ip-address", values: [nic.private_ipv4.network.to_s]},
          {name: "tag:Name", values: [nic.name]},
        ],
      }).and_call_original
      expect { nx.create_network_interface }.to hop("assign_ipv6_address")
      expect(nic.nic_aws_resource.reload.network_interface_id).to eq("eni-existing123")
    end

    it "naps when IP is in use by its own network interface that is not available yet" do
      expect(client).to receive(:create_network_interface).and_raise(Aws::EC2::Errors::InvalidIPAddressInUse.new(nil, "The IP address '10.0.0.1' is already in use."))
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{network_interface_id: "eni-existing123", status: "pending"}])
      expect { nx.create_network_interface }.to nap(1)
    end

    it "reallocates the private IP when it is in use by a network interface created for something else" do
      aws_subnet = AwsSubnet.first(private_subnet_aws_resource_id: nic.private_subnet.private_subnet_aws_resource.id, subnet_id: "subnet-0123456789abcdefg")
      nic.nic_aws_resource.update(aws_subnet_id: aws_subnet.id)
      old_ip = nic.private_ipv4.network.to_s
      expect(client).to receive(:create_network_interface).and_raise(Aws::EC2::Errors::InvalidIPAddressInUse.new(nil, "The IP address '10.0.0.1' is already in use."))
      client.stub_responses(:describe_network_interfaces, network_interfaces: [])
      logged = nil
      expect(Clog).to receive(:emit).with("NIC private IP is taken by another network interface, reallocating", instance_of(Hash)).and_wrap_original do |original, message, metadata|
        logged = metadata.dup
        original.call(message, metadata)
      end
      expect { nx.create_network_interface }.to nap(0)
      new_ip = nic.reload.private_ipv4
      expect(logged).to eq({nic_ip_reallocated: {nic: nic.ubid, from: old_ip, to: new_ip.to_s}})
      expect(new_ip.network.to_s).not_to eq(old_ip)
      expect(new_ip.netmask.prefix_len).to eq(32)
      expect(NetAddr::IPv4Net.parse(aws_subnet.ipv4_cidr.to_s).contains(new_ip.network)).to be(true)
    end

    it "saves no network interface id when a later AWS call fails" do
      client.stub_responses(:create_network_interface, network_interface: {network_interface_id: "eni-0123456789abcdefg"})
      client.stub_responses(:modify_network_interface_attribute, Aws::EC2::Errors::UnauthorizedOperation.new(nil, "denied"))

      expect { nx.create_network_interface }.to raise_error(Aws::EC2::Errors::UnauthorizedOperation)
      expect(nic.nic_aws_resource.reload.network_interface_id).to be_nil
    end
  end

  describe "#assign_ipv6_address" do
    it "assigns an IPv6 address" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{ipv_6_addresses: []}])
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      client.stub_responses(:assign_ipv_6_addresses)
      expect(client).to receive(:assign_ipv_6_addresses).with({network_interface_id: "eni-0123456789abcdefg", ipv_6_address_count: 1}).and_call_original
      expect { nx.assign_ipv6_address }.to hop("wait_network_interface_created")
    end

    it "skips assigning IPv6 addresses if already assigned" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{ipv_6_addresses: [{ipv_6_address: "2a01:4f8:173:1ed3::1"}]}])
      expect(client).not_to receive(:assign_ipv_6_addresses)
      expect { nx.assign_ipv6_address }.to hop("wait_network_interface_created")
    end

    it "naps while waiting for the network interface" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [])
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect { nx.assign_ipv6_address }.to nap(1)
    end
  end

  describe "#wait_network_interface_created" do
    it "checks if network interface is available, if not naps" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{status: "pending"}])
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect(client).to receive(:describe_network_interfaces).with({filters: [{name: "network-interface-id", values: ["eni-0123456789abcdefg"]}]}).and_call_original
      expect { nx.wait_network_interface_created }.to nap(1)
    end

    it "checks if network interface is available, if it is, it allocates an elastic ip and associates it with the network interface" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{status: "available"}])
      client.stub_responses(:allocate_address, allocation_id: "eip-0123456789abcdefg")
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect(client).to receive(:describe_network_interfaces).with({filters: [{name: "network-interface-id", values: ["eni-0123456789abcdefg"]}]}).and_call_original

      expect { nx.wait_network_interface_created }.to hop("allocate_eip")
    end

    it "skips elastic ip when the nic has no eip, clearing the EIP deadline and resolving its page" do
      nic.nic_aws_resource.update(use_eip: false)
      refresh_frame(nx, new_values: {"deadline_target" => "attach_eip_network_interface", "deadline_at" => (Time.now + 60).to_s})
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{status: "available"}])
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      page = Prog::PageNexus.assemble("deadline", ["Deadline", st.id, st.prog, "attach_eip_network_interface"], st.ubid, resource_id: st.id).subject

      expect { nx.wait_network_interface_created }.to hop("wait")
      expect(frame_value(nx, "deadline_target")).to be_nil
      expect(frame_value(nx, "deadline_at")).to be_nil
      expect(Page[page.id].resolve_set?(cached: false)).to be true
    end
  end

  describe "#allocate_eip" do
    let(:eip_tag_query) { {filters: [{name: "tag:Name", values: ["eni-0123456789abcdefg"]}]} }

    before { nic.nic_aws_resource.update(network_interface_id: "eni-0123456789abcdefg") }

    it "allocates an elastic ip tagged with the network interface id" do
      client.stub_responses(:describe_addresses, addresses: [])
      client.stub_responses(:allocate_address, allocation_id: "eip-0123456789abcdefg")
      expect(client).to receive(:describe_addresses).with(eip_tag_query).and_call_original
      expect(client).to receive(:allocate_address).with(tag_specifications: Util.aws_tag_specifications("elastic-ip", "eni-0123456789abcdefg")).and_call_original
      expect { nx.allocate_eip }.to hop("attach_eip_network_interface")
      expect(nic.nic_aws_resource.reload.eip_allocation_id).to eq("eip-0123456789abcdefg")
    end

    it "reuses an existing elastic ip tagged with the network interface id" do
      client.stub_responses(:describe_addresses, addresses: [{allocation_id: "eip-0123456789abcdefg"}])
      expect(client).to receive(:describe_addresses).with(eip_tag_query).and_call_original
      expect(client).not_to receive(:allocate_address)
      expect { nx.allocate_eip }.to hop("attach_eip_network_interface")
      expect(nic.nic_aws_resource.reload.eip_allocation_id).to eq("eip-0123456789abcdefg")
    end
  end

  describe "#attach_eip_network_interface" do
    it "associates the elastic ip with the network interface" do
      expect(nic.nic_aws_resource).to receive(:eip_allocation_id).and_return("eip-0123456789abcdefg").at_least(:once)
      client.stub_responses(:describe_addresses, addresses: [{allocation_id: "eip-0123456789abcdefg", network_interface_id: nil}])
      client.stub_responses(:associate_address)
      expect(client).to receive(:associate_address).with({allocation_id: "eip-0123456789abcdefg", network_interface_id: nic.nic_aws_resource.network_interface_id}).and_call_original
      expect { nx.attach_eip_network_interface }.to hop("wait")
    end

    it "associates the elastic ip with the network interface if it has no addresses" do
      expect(nic.nic_aws_resource).to receive(:eip_allocation_id).and_return("eip-0123456789abcdefg").at_least(:once)
      client.stub_responses(:describe_addresses, addresses: [])
      client.stub_responses(:associate_address)
      expect(client).not_to receive(:associate_address)
      expect { nx.attach_eip_network_interface }.to nap(1)
    end

    it "skips association if elastic ip is already associated" do
      client.stub_responses(:describe_addresses, addresses: [{allocation_id: "eip-0123456789abcdefg", network_interface_id: "eni-existing"}])
      expect(client).not_to receive(:associate_address)
      expect { nx.attach_eip_network_interface }.to hop("wait")
    end
  end

  describe "#wait" do
    it "naps forever" do
      expect { nx.wait }.to nap(1000000000)
    end
  end

  describe "#destroy" do
    it "hops to destroy_entities if the nic_aws_resource is not found" do
      expect(nic).to receive(:nic_aws_resource).and_return(nil).at_least(:once)
      expect { nx.destroy }.to hop("destroy_entities")
    end

    it "hops to destroy_entities for an AWS-managed nic without deleting the interface" do
      nic.nic_aws_resource.update(create_network_interface: false, network_interface_id: "eni-aws-created")
      expect(client).not_to receive(:delete_network_interface)
      expect { nx.destroy }.to hop("destroy_entities")
    end

    it "deletes the network interface" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{status: "available"}])
      client.stub_responses(:delete_network_interface)
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect(client).to receive(:delete_network_interface).with({network_interface_id: "eni-0123456789abcdefg"}).and_call_original
      expect { nx.destroy }.to hop("release_eip")
    end

    it "doesn't nap if network_interfaces are empty" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [])
      client.stub_responses(:delete_network_interface, Aws::EC2::Errors::InvalidNetworkInterfaceIDNotFound.new(nil, "The network interface 'eni-0123456789abcdefg' does not exist."))
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect { nx.destroy }.to hop("release_eip")
    end

    it "hops to release_eip if the network interface is not found" do
      client.stub_responses(:delete_network_interface, Aws::EC2::Errors::InvalidNetworkInterfaceIDNotFound.new(nil, "The network interface 'eni-0123456789abcdefg' does not exist."))
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect { nx.destroy }.to hop("release_eip")
    end

    it "naps if the network interface is in use" do
      client.stub_responses(:describe_network_interfaces, network_interfaces: [{status: "available"}])
      client.stub_responses(:delete_network_interface, Aws::EC2::Errors::InvalidParameterValue.new(nil, "Network interface 'eni-0123456789abcdefg' is currently in use."))
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect(client).to receive(:delete_network_interface).with({network_interface_id: "eni-0123456789abcdefg"}).and_call_original
      expect(Clog).to receive(:emit).with("Network interface is in use", instance_of(Hash))
      expect { nx.destroy }.to nap(5)
    end

    it "raises an error if the network interface could not be deleted" do
      client.stub_responses(:delete_network_interface, Aws::EC2::Errors::InvalidParameterValue.new(nil, "Unrelated error"))
      expect(nic.nic_aws_resource).to receive(:network_interface_id).and_return("eni-0123456789abcdefg").at_least(:once)
      expect { nx.destroy }.to raise_error(Aws::EC2::Errors::InvalidParameterValue, "Unrelated error")
    end
  end

  describe "#release_eip" do
    it "releases the elastic ip" do
      expect(nic.nic_aws_resource).to receive(:eip_allocation_id).and_return("eip-0123456789abcdefg").at_least(:once)
      client.stub_responses(:release_address)
      expect(client).to receive(:release_address).with({allocation_id: "eip-0123456789abcdefg"}).and_call_original
      expect { nx.release_eip }.to hop("destroy_entities")
    end

    it "gracefully continues if the nic is not found" do
      expect(nic.nic_aws_resource).to receive(:eip_allocation_id).and_return(nil).at_least(:once)
      expect { nx.release_eip }.to hop("destroy_entities")
    end

    it "gracefully continues if the nic_aws_resource is not found" do
      expect(nic).to receive(:nic_aws_resource).and_return(nil).at_least(:once)
      expect { nx.release_eip }.to hop("destroy_entities")
    end

    it "hops to destroy_entities if the eip_allocation_id is found" do
      expect(nic.nic_aws_resource).to receive(:eip_allocation_id).and_return("eip-0123456789abcdefg").at_least(:once)
      expect { nx.release_eip }.to hop("destroy_entities")
    end

    it "hops to destroy_entities if the address is already released" do
      client.stub_responses(:describe_addresses, addresses: [{allocation_id: "eip-0123456789abcdefg"}])
      client.stub_responses(:release_address, Aws::EC2::Errors::InvalidAllocationIDNotFound.new(nil, "The address 'eip-0123456789abcdefg' does not exist."))
      expect { nx.release_eip }.to hop("destroy_entities")
    end
  end

  describe "#destroy_entities" do
    it "refreshes the keys and destroys the nic" do
      expect(nic.nic_aws_resource).to receive(:destroy)
      expect(nic).to receive(:destroy)
      expect { nx.destroy_entities }.to exit({"msg" => "nic deleted"})
    end

    it "gracefully continues if the nic.nic_aws_resource is not found" do
      expect(nic).to receive(:nic_aws_resource).and_return(nil).at_least(:once)
      expect(nic).to receive(:destroy).and_return(true).once
      expect { nx.destroy_entities }.to exit({"msg" => "nic deleted"})
    end

    it "gracefully continues if the nic is not found" do
      expect(nx).to receive(:nic).and_return(nil).at_least(:once)
      expect { nx.destroy_entities }.to exit({"msg" => "nic deleted"})
    end
  end

  describe "run-through" do
    it "calls AWS in allocate_eip before opening the transaction and writes inside it" do
      nic.nic_aws_resource.update(network_interface_id: "eni-0123456789abcdefg")
      st.update(label: "allocate_eip")
      transaction_started = false
      allow(Prog::Base).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        transaction_started = true
        m.call(**kwargs, &block)
      end
      transaction_flags = []
      stub_and_record = lambda do |operation, response|
        client.stub_responses(operation, ->(_) {
          transaction_flags << transaction_started
          response
        })
      end
      stub_and_record.call(:describe_addresses, {addresses: []})
      stub_and_record.call(:allocate_address, {allocation_id: "eip-0123456789abcdefg"})

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(transaction_flags).to eq([false, false])
      expect(transaction_started).to be true
      expect(nic.nic_aws_resource.reload.eip_allocation_id).to eq("eip-0123456789abcdefg")
      expect(st.reload.label).to eq("attach_eip_network_interface")
    end
  end
end

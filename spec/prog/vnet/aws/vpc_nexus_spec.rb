# frozen_string_literal: true

RSpec.describe Prog::Vnet::Aws::VpcNexus do
  subject(:nx) { described_class.new(ps.strand) }

  let(:ps) {
    prj = Project.create(name: "test-prj")
    loc = Location.create(name: "us-west-2", provider: "aws", project_id: prj.id, display_name: "aws-us-west-2", ui_name: "AWS US East 1", visible: true)
    LocationCredentialAws.create_with_id(loc.id, access_key: "stubbed-akid", secret_key: "stubbed-secret")
    az_a = LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    ps = Prog::Vnet::SubnetNexus.assemble(prj.id, name: "test-ps", location_id: loc.id).subject
    # SubnetNexus.assemble creates PrivateSubnetAwsResource and AwsSubnet records
    # Update them with the test values
    ps.private_subnet_aws_resource.update(
      vpc_id: "vpc-0123456789abcdefg",
      internet_gateway_id: "igw-0123456789abcdefg",
      route_table_id: "rtb-0123456789abcdefg",
      user_security_group_id: "sg-0123456789abcdefg",
      mgmt_security_group_id: "sg-0123456789abcdefg",
    )
    aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: ps.private_subnet_aws_resource.id, location_aws_az_id: az_a.id).first
    aws_subnet.update(subnet_id: "subnet-0123456789abcdefg", ipv6_cidr: "2600:1f14:1000::/64")
    ps
  }

  let(:location) { ps.location }
  let(:client) { Aws::EC2::Client.new(stub_responses: true) }
  let(:aws_resource) { nx.private_subnet.private_subnet_aws_resource }

  before do
    aws_credentials = Aws::Credentials.new("stubbed-akid", "stubbed-secret")
    allow(Aws::Credentials).to receive(:new).with("stubbed-akid", "stubbed-secret").and_return(aws_credentials)
    allow(Aws::EC2::Client).to receive(:new).with(credentials: aws_credentials, region: "us-west-2", retry_limit: 3).and_return(client)
  end

  describe "#transaction_around_run?" do
    it "is false only for the creation labels that call the AWS API" do
      labels = described_class.labels.map(&:to_s).reject do
        nx.strand.label = it
        nx.transaction_around_run?
      end
      expect(labels).to eq(%w[start wait_vpc_created create_route_table create_az_subnets associate_az_route_tables create_guardduty_endpoint])
    end
  end

  describe "#start" do
    before { aws_resource.update(vpc_id: nil) }

    it "creates a vpc tagged with the subnet ubid and hops to wait_vpc_created" do
      client.stub_responses(:describe_vpcs, vpcs: [])
      client.stub_responses(:create_vpc, vpc: {vpc_id: "vpc-0123456789abcdefg"})
      expect(client).to receive(:create_vpc).with({cidr_block: ps.net4.to_s, amazon_provided_ipv_6_cidr_block: true, tag_specifications: Util.aws_tag_specifications("vpc", ps.name, {"ubicloud_private_subnet_id" => ps.ubid})}).and_call_original
      expect { nx.start }.to hop("wait_vpc_created")
        .and change { aws_resource.reload.vpc_id }.from(nil).to("vpc-0123456789abcdefg")
      expect(nx.strand.stack.first["deadline_target"]).to eq("wait")
    end

    it "recovers a vpc a prior attempt created, found by the subnet ubid tag, without creating one" do
      client.stub_responses(:describe_vpcs, vpcs: [{vpc_id: "vpc-existing"}])
      expect(client).to receive(:describe_vpcs).with({filters: [{name: "tag:ubicloud_private_subnet_id", values: [ps.ubid]}]}).and_call_original
      expect(client).not_to receive(:create_vpc)
      expect { nx.start }.to hop("wait_vpc_created")
        .and change { aws_resource.reload.vpc_id }.from(nil).to("vpc-existing")
    end

    it "uses the stored vpc_id without describing or creating a vpc" do
      aws_resource.update(vpc_id: "vpc-stored")
      expect(client).not_to receive(:describe_vpcs)
      expect(client).not_to receive(:create_vpc)
      expect { nx.start }.to hop("wait_vpc_created")
      expect(aws_resource.reload.vpc_id).to eq("vpc-stored")
    end

    it "does not adopt a vpc that only matches by Name (cross-tenant regression guard)" do
      # A different tenant's VPC in the same shared AWS account, tagged with
      # this subnet's Name but a different ubid. The ubid-scoped lookup must
      # not return it, so a fresh VPC is created instead.
      describe_filters = []
      client.stub_responses(:describe_vpcs, ->(ctx) {
        describe_filters << ctx.params[:filters]
        {vpcs: []}
      })
      client.stub_responses(:create_vpc, vpc: {vpc_id: "vpc-fresh"})
      expect { nx.start }.to hop("wait_vpc_created")
        .and change { aws_resource.reload.vpc_id }.from(nil).to("vpc-fresh")
      expect(describe_filters.flatten).to include(name: "tag:ubicloud_private_subnet_id", values: [ps.ubid])
      expect(describe_filters.flatten.map { it[:name] }).not_to include("tag:Name")
    end
  end

  describe "#wait_vpc_created" do
    before do
      allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["0.0.0.0/0", "::/0"])
      client.stub_responses(:modify_vpc_attribute)
      client.stub_responses(:create_security_group, group_id: "sg-single")
      client.stub_responses(:authorize_security_group_ingress)
      client.stub_responses(:describe_security_groups, security_groups: [{group_id: "sg-default", group_name: "default"}])
      ps.firewalls.each { it.firewall_rules.each(&:destroy) }
      ps.reload
    end

    it "checks if vpc is available, if not naps" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "pending", vpc_id: "vpc-0123456789abcdefg"}])
      expect { nx.wait_vpc_created }.to nap(1)
    end

    it "creates a single security group serving both roles and authorizes ingress" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      expect(client).to receive(:describe_vpcs).with({filters: [{name: "vpc-id", values: ["vpc-0123456789abcdefg"]}]}).and_call_original
      expect(client).to receive(:create_security_group).with({group_name: "aws-us-west-2-#{ps.ubid}-user", description: "User security group for aws-us-west-2-#{ps.ubid}", vpc_id: "vpc-0123456789abcdefg", tag_specifications: Util.aws_tag_specifications("security-group", ps.name)}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 80, ip_ranges: [{cidr_ip: "0.0.0.1/32"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "0.0.0.0/0"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ipv_6_ranges: [{cidr_ipv_6: "::/0"}]}]}).and_call_original
      FirewallRule.create(firewall_id: ps.firewalls.first.id, cidr: "0.0.0.1/32", port_range: 22..80)
      expect { nx.wait_vpc_created }.to hop("create_route_table")
      expect(aws_resource.reload.user_security_group_id).to eq("sg-single")
      expect(aws_resource.mgmt_security_group_id).to eq("sg-single")
    end

    it "does not create a security group if it already exists" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:create_security_group, Aws::EC2::Errors::InvalidGroupDuplicate.new(nil, nil))
      client.stub_responses(:describe_security_groups, security_groups: [{group_id: "sg-existing"}])
      FirewallRule.create(firewall_id: ps.firewalls.first.id, cidr: "0.0.0.1/32", port_range: 22..80)
      FirewallRule.create(firewall_id: ps.firewalls.first.id, cidr: "::/32", port_range: 22..80)
      expect { nx.wait_vpc_created }.to hop("create_route_table")
      expect(aws_resource.reload.user_security_group_id).to eq("sg-existing")
      expect(aws_resource.mgmt_security_group_id).to eq("sg-existing")
    end

    it "creates a separate mgmt security group when a management nic was requested" do
      Prog::Vnet::NicNexus.assemble(ps.id, name: "test-mgmt-nic", is_management: true)
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:create_security_group, [{group_id: "sg-user"}, {group_id: "sg-mgmt"}])
      expect(client).to receive(:create_security_group).with(hash_including(group_name: "aws-us-west-2-#{ps.ubid}-user")).and_call_original
      expect(client).to receive(:create_security_group).with(hash_including(group_name: "aws-us-west-2-#{ps.ubid}-mgmt")).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-mgmt", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "0.0.0.0/0"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-mgmt", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ipv_6_ranges: [{cidr_ipv_6: "::/0"}]}]}).and_call_original
      expect { nx.wait_vpc_created }.to hop("create_route_table")
      expect(aws_resource.reload.user_security_group_id).to eq("sg-user")
      expect(aws_resource.mgmt_security_group_id).to eq("sg-mgmt")
    end

    it "authorizes mgmt SSH ingress from each control_plane_outbound_cidrs entry, routing IPv6 cidrs to ipv_6_ranges" do
      Prog::Vnet::NicNexus.assemble(ps.id, name: "test-mgmt-nic", is_management: true)
      allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["100.64.0.0/10", "192.0.2.0/24", "fd00::/8"])
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:create_security_group, [{group_id: "sg-user"}, {group_id: "sg-mgmt"}])
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-mgmt", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "100.64.0.0/10"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-mgmt", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "192.0.2.0/24"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-mgmt", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ipv_6_ranges: [{cidr_ipv_6: "fd00::/8"}]}]}).and_call_original
      expect { nx.wait_vpc_created }.to hop("create_route_table")
      expect(aws_resource.reload.mgmt_security_group_id).to eq("sg-mgmt")
    end

    it "skips security group ingress rule if it already exists" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:authorize_security_group_ingress, Aws::EC2::Errors::InvalidPermissionDuplicate.new(nil, nil), Aws::EC2::Errors::InvalidPermissionDuplicate.new(nil, nil))
      FirewallRule.create(firewall_id: ps.firewalls.first.id, cidr: "0.0.0.1/32", port_range: 22..80)
      expect { nx.wait_vpc_created }.to hop("create_route_table")
    end

    it "naps until the default security group is visible" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:describe_security_groups, security_groups: [])
      expect { nx.wait_vpc_created }.to nap(1)
      expect(aws_resource.reload.user_security_group_id).to eq("sg-single")
    end

    it "saves no security group ids when a later AWS call fails" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:authorize_security_group_ingress, Aws::EC2::Errors::UnauthorizedOperation.new(nil, "denied"))

      expect { nx.wait_vpc_created }.to raise_error(Aws::EC2::Errors::UnauthorizedOperation)
      expect(aws_resource.reload.user_security_group_id).to eq("sg-0123456789abcdefg")
    end

    it "strips rules from the default security group" do
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      client.stub_responses(:describe_security_groups, security_groups: [{
        group_id: "sg-default",
        group_name: "default",
        ip_permissions: [{ip_protocol: "-1", user_id_group_pairs: [{group_id: "sg-default"}]}],
        ip_permissions_egress: [{ip_protocol: "-1", ip_ranges: [{cidr_ip: "0.0.0.0/0"}]}],
      }])
      expect(client).to receive(:describe_security_groups).with({filters: [{name: "vpc-id", values: ["vpc-0123456789abcdefg"]}, {name: "group-name", values: ["default"]}]}).and_call_original
      expect(client).to receive(:revoke_security_group_ingress).with(hash_including(group_id: "sg-default")).and_call_original
      expect(client).to receive(:revoke_security_group_egress).with(hash_including(group_id: "sg-default")).and_call_original
      expect { nx.wait_vpc_created }.to hop("create_route_table")
    end

    it "authorizes 443 ingress on the mgmt security group when the aws_cloudwatch_logs feature flag is on" do
      nx.private_subnet.project.set_ff_aws_cloudwatch_logs(true)
      client.stub_responses(:describe_vpcs, vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}])
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "0.0.0.0/0"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ipv_6_ranges: [{cidr_ipv_6: "::/0"}]}]}).and_call_original
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-single", ip_permissions: [{ip_protocol: "tcp", from_port: 443, to_port: 443, ip_ranges: [{cidr_ip: ps.net4.to_s}]}]}).and_call_original
      expect { nx.wait_vpc_created }.to hop("create_route_table")
    end
  end

  describe "#allow_ingress" do
    it "authorizes an IPv4 cidr via ip_ranges" do
      client.stub_responses(:authorize_security_group_ingress)
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-test", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: "203.0.113.0/24"}]}]}).and_call_original
      nx.allow_ingress("sg-test", 22, 22, "203.0.113.0/24")
    end

    it "authorizes an IPv6 cidr via ipv_6_ranges" do
      client.stub_responses(:authorize_security_group_ingress)
      expect(client).to receive(:authorize_security_group_ingress).with({group_id: "sg-test", ip_permissions: [{ip_protocol: "tcp", from_port: 22, to_port: 22, ipv_6_ranges: [{cidr_ipv_6: "2001:db8::/32"}]}]}).and_call_original
      nx.allow_ingress("sg-test", 22, 22, "2001:db8::/32")
    end

    it "swallows a duplicate permission for either family" do
      client.stub_responses(:authorize_security_group_ingress, Aws::EC2::Errors::InvalidPermissionDuplicate.new(nil, nil))
      expect { nx.allow_ingress("sg-test", 22, 22, "2001:db8::/32") }.not_to raise_error
    end
  end

  describe "#create_route_table" do
    before { aws_resource.update(internet_gateway_id: nil, route_table_id: nil) }

    it "creates a route table with new internet gateway" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [])
      client.stub_responses(:create_internet_gateway, internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"})
      client.stub_responses(:create_route)
      client.stub_responses(:attach_internet_gateway)
      client.stub_responses(:associate_route_table)
      expect(client).to receive(:attach_internet_gateway).with({internet_gateway_id: "igw-0123456789abcdefg", vpc_id: "vpc-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_ipv_6_cidr_block: "::/0", gateway_id: "igw-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_cidr_block: "0.0.0.0/0", gateway_id: "igw-0123456789abcdefg"}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
        .and change { aws_resource.reload.internet_gateway_id }.from(nil).to("igw-0123456789abcdefg")
        .and change { aws_resource.reload.route_table_id }.from(nil).to("rtb-0123456789abcdefg")
    end

    it "tags the internet gateway with the subnet ubid and never looks it up by Name" do
      igw_filters = []
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, ->(ctx) {
        igw_filters << ctx.params[:filters]
        {internet_gateways: []}
      })
      client.stub_responses(:create_internet_gateway, internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"})
      client.stub_responses(:create_route)
      client.stub_responses(:attach_internet_gateway)
      client.stub_responses(:associate_route_table)
      expect(client).to receive(:create_internet_gateway).with({tag_specifications: Util.aws_tag_specifications("internet-gateway", ps.name, {"ubicloud_private_subnet_id" => ps.ubid})}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
      expect(igw_filters.flatten).to include(name: "tag:ubicloud_private_subnet_id", values: [ps.ubid])
      expect(igw_filters.flatten.map { it[:name] }).not_to include("tag:Name")
    end

    it "looks up a stored internet gateway by id rather than by tag" do
      aws_resource.update(internet_gateway_id: "igw-stored")
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [{internet_gateway_id: "igw-stored", attachments: [{vpc_id: "vpc-0123456789abcdefg"}]}])
      client.stub_responses(:create_route)
      client.stub_responses(:associate_route_table)
      expect(client).to receive(:describe_internet_gateways).with({filters: [{name: "internet-gateway-id", values: ["igw-stored"]}]}).and_call_original
      expect(client).not_to receive(:create_internet_gateway)
      expect(client).not_to receive(:attach_internet_gateway)
      expect { nx.create_route_table }.to hop("create_az_subnets")
    end

    it "reuses existing internet gateway and attaches if needed" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [{internet_gateway_id: "igw-existing", attachments: []}])
      client.stub_responses(:create_route)
      client.stub_responses(:attach_internet_gateway)
      client.stub_responses(:associate_route_table)
      expect(client).not_to receive(:create_internet_gateway)
      expect(client).to receive(:attach_internet_gateway).with({internet_gateway_id: "igw-existing", vpc_id: "vpc-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_ipv_6_cidr_block: "::/0", gateway_id: "igw-existing"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_cidr_block: "0.0.0.0/0", gateway_id: "igw-existing"}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
        .and change { aws_resource.reload.internet_gateway_id }.from(nil).to("igw-existing")
        .and change { aws_resource.reload.route_table_id }.from(nil).to("rtb-0123456789abcdefg")
    end

    it "reuses existing internet gateway and skips attachment if already attached" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [{internet_gateway_id: "igw-existing", attachments: [{vpc_id: "vpc-0123456789abcdefg"}]}])
      client.stub_responses(:create_route)
      client.stub_responses(:associate_route_table)
      expect(client).not_to receive(:create_internet_gateway)
      expect(client).not_to receive(:attach_internet_gateway)
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_ipv_6_cidr_block: "::/0", gateway_id: "igw-existing"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_cidr_block: "0.0.0.0/0", gateway_id: "igw-existing"}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
        .and change { aws_resource.reload.internet_gateway_id }.from(nil).to("igw-existing")
        .and change { aws_resource.reload.route_table_id }.from(nil).to("rtb-0123456789abcdefg")
    end

    it "omits if the route already exists" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [])
      client.stub_responses(:create_internet_gateway, internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"})
      client.stub_responses(:create_route, Aws::EC2::Errors::RouteAlreadyExists.new(nil, nil))
      client.stub_responses(:attach_internet_gateway)
      expect(client).to receive(:describe_route_tables).with({filters: [{name: "vpc-id", values: ["vpc-0123456789abcdefg"]}]}).and_call_original
      expect(client).to receive(:attach_internet_gateway).with({internet_gateway_id: "igw-0123456789abcdefg", vpc_id: "vpc-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_ipv_6_cidr_block: "::/0", gateway_id: "igw-0123456789abcdefg"}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
        .and change { aws_resource.reload.internet_gateway_id }.from(nil).to("igw-0123456789abcdefg")
        .and change { aws_resource.reload.route_table_id }.from(nil).to("rtb-0123456789abcdefg")
    end

    it "skips route table association if already associated" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: [{subnet_id: "subnet-existing"}]}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [])
      client.stub_responses(:create_internet_gateway, internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"})
      client.stub_responses(:create_route)
      client.stub_responses(:attach_internet_gateway)
      expect(client).not_to receive(:associate_route_table)
      expect(client).to receive(:attach_internet_gateway).with({internet_gateway_id: "igw-0123456789abcdefg", vpc_id: "vpc-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_ipv_6_cidr_block: "::/0", gateway_id: "igw-0123456789abcdefg"}).and_call_original
      expect(client).to receive(:create_route).with({route_table_id: "rtb-0123456789abcdefg", destination_cidr_block: "0.0.0.0/0", gateway_id: "igw-0123456789abcdefg"}).and_call_original
      expect { nx.create_route_table }.to hop("create_az_subnets")
        .and change { aws_resource.reload.internet_gateway_id }.from(nil).to("igw-0123456789abcdefg")
        .and change { aws_resource.reload.route_table_id }.from(nil).to("rtb-0123456789abcdefg")
    end

    it "saves nothing when attaching the internet gateway fails" do
      client.stub_responses(:describe_route_tables, route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}])
      client.stub_responses(:describe_internet_gateways, internet_gateways: [])
      client.stub_responses(:create_internet_gateway, internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"})
      client.stub_responses(:attach_internet_gateway, Aws::EC2::Errors::UnauthorizedOperation.new(nil, "denied"))

      expect { nx.create_route_table }.to raise_error(Aws::EC2::Errors::UnauthorizedOperation)
      expect(aws_resource.reload.internet_gateway_id).to be_nil
      expect(aws_resource.route_table_id).to be_nil
    end
  end

  describe "#create_az_subnets" do
    let(:az_a) { location.location_azs_dataset.where(az: "a").first }
    let(:az_b) { LocationAz.create(location_id: location.id, az: "b", zone_id: "usw2-az2") }

    before do
      # Reset the AWS subnets to pre-creation state (no subnet_id, no ipv6_cidr)
      AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).update(subnet_id: nil, ipv6_cidr: nil)
      # Add AZ b and create its AwsSubnet record (simulating what assemble does for all AZs)
      az_b
      AwsSubnet.create(
        private_subnet_aws_resource_id: aws_resource.id,
        location_aws_az_id: az_b.id,
        ipv4_cidr: ps.net4.nth_subnet(24, 1).to_s,
      )
      client.stub_responses(:describe_vpcs, vpcs: [{vpc_id: "vpc-0123456789abcdefg", ipv_6_cidr_block_association_set: [{ipv_6_cidr_block: "2600:1f14:1000::/56"}]}])
      client.stub_responses(:create_subnet, ->(context) {
        az = context.params[:availability_zone]
        {subnet: {subnet_id: "subnet-#{az}", ipv_6_cidr_block_association_set: [{ipv_6_cidr_block: context.params[:ipv_6_cidr_block]}]}}
      })
      client.stub_responses(:modify_subnet_attribute)
    end

    it "creates AWS subnets, updates records, and hops to associate_az_route_tables" do
      expect(client).to receive(:create_subnet).twice.and_call_original
      expect(client).to receive(:modify_subnet_attribute).twice.and_call_original
      expect { nx.create_az_subnets }.to hop("associate_az_route_tables")
      expect(AwsSubnet.count).to eq(2)
      expect(AwsSubnet.where(location_aws_az_id: az_a.id).first.subnet_id).to eq("subnet-us-west-2a")
      expect(AwsSubnet.where(location_aws_az_id: az_b.id).first.subnet_id).to eq("subnet-us-west-2b")
    end

    it "describes existing subnets when subnet_id is already set" do
      AwsSubnet.where(location_aws_az_id: az_a.id).update(subnet_id: "subnet-existing-a", ipv6_cidr: "2600:1f14:1000::/64")
      client.stub_responses(:describe_subnets, subnets: [{subnet_id: "subnet-existing-a", ipv_6_cidr_block_association_set: [{ipv_6_cidr_block: "2600:1f14:1000::/64"}]}])
      expect(client).to receive(:describe_subnets).once.and_call_original
      expect(client).to receive(:create_subnet).once.and_call_original
      expect(client).to receive(:modify_subnet_attribute).twice.and_call_original
      expect { nx.create_az_subnets }.to hop("associate_az_route_tables")
      expect(AwsSubnet.count).to eq(2)
      expect(AwsSubnet.where(location_aws_az_id: az_a.id).first.subnet_id).to eq("subnet-existing-a")
    end

    it "recovers from partial failure by catching InvalidSubnetConflict and finding existing subnet" do
      ipv4_cidr_a = ps.net4.nth_subnet(24, 0).to_s
      client.stub_responses(:create_subnet, ->(context) {
        az = context.params[:availability_zone]
        if az == "us-west-2a"
          raise Aws::EC2::Errors::InvalidSubnetConflict.new(nil, "The CIDR conflicts with another subnet")
        else
          {subnet: {subnet_id: "subnet-#{az}", ipv_6_cidr_block_association_set: [{ipv_6_cidr_block: context.params[:ipv_6_cidr_block]}]}}
        end
      })
      client.stub_responses(:describe_subnets, subnets: [
        {subnet_id: "subnet-recovered-a", availability_zone: "us-west-2a", cidr_block: ipv4_cidr_a, ipv_6_cidr_block_association_set: [{ipv_6_cidr_block: "2600:1f14:1000::/64"}]},
      ])
      expect(client).to receive(:create_subnet).twice.and_call_original
      expect(client).to receive(:describe_subnets).once.and_call_original
      expect(client).to receive(:modify_subnet_attribute).twice.and_call_original
      expect { nx.create_az_subnets }.to hop("associate_az_route_tables")
      expect(AwsSubnet.count).to eq(2)
      expect(AwsSubnet.where(location_aws_az_id: az_a.id).first.subnet_id).to eq("subnet-recovered-a")
      expect(AwsSubnet.where(location_aws_az_id: az_b.id).first.subnet_id).to eq("subnet-us-west-2b")
    end

    it "fails if subnet conflict occurs but no matching subnet is found" do
      client.stub_responses(:create_subnet, Aws::EC2::Errors::InvalidSubnetConflict.new(nil, "The CIDR conflicts"))
      client.stub_responses(:describe_subnets, subnets: [])
      expect { nx.create_az_subnets }.to raise_error(RuntimeError, /Subnet conflict but no matching subnet found/)
    end

    it "saves no subnet ids when a later AWS call fails" do
      client.stub_responses(:modify_subnet_attribute, {}, Aws::EC2::Errors::UnauthorizedOperation.new(nil, "denied"))

      expect { nx.create_az_subnets }.to raise_error(Aws::EC2::Errors::UnauthorizedOperation)
      expect(AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).select_map(:subnet_id)).to eq([nil, nil])
    end
  end

  describe "#associate_az_route_tables" do
    let(:az_a) { location.location_azs_dataset.where(az: "a").first }

    it "associates route tables for all subnets and hops to create_guardduty_endpoint" do
      expect(client).to receive(:associate_route_table).with({
        route_table_id: "rtb-0123456789abcdefg",
        subnet_id: "subnet-0123456789abcdefg",
      }).and_call_original
      client.stub_responses(:associate_route_table)
      expect { nx.associate_az_route_tables }.to hop("create_guardduty_endpoint")
    end

    it "ignores ResourceAlreadyAssociated errors" do
      client.stub_responses(:associate_route_table, Aws::EC2::Errors::ResourceAlreadyAssociated.new(nil, nil))
      expect { nx.associate_az_route_tables }.to hop("create_guardduty_endpoint")
    end
  end

  describe "#create_guardduty_endpoint" do
    it "hops to wait without creating an endpoint when the feature flag is off" do
      expect(client).not_to receive(:create_vpc_endpoint)
      expect { nx.create_guardduty_endpoint }.to hop("wait")
    end

    context "when the aws_cloudwatch_logs feature flag is on" do
      before { nx.private_subnet.project.set_ff_aws_cloudwatch_logs(true) }

      it "creates the guardduty-data interface endpoint and hops to wait" do
        client.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [])
        client.stub_responses(:create_vpc_endpoint, vpc_endpoint: {vpc_endpoint_id: "vpce-0123456789abcdefg"})
        # 443 ingress is provided via the postgres internal firewall, not added here
        expect(client).not_to receive(:authorize_security_group_ingress)
        expect(client).to receive(:create_vpc_endpoint).with({
          vpc_endpoint_type: "Interface",
          vpc_id: "vpc-0123456789abcdefg",
          service_name: "com.amazonaws.us-west-2.guardduty-data",
          subnet_ids: ["subnet-0123456789abcdefg"],
          security_group_ids: ["sg-0123456789abcdefg"],
          private_dns_enabled: true,
          tag_specifications: Util.aws_tag_specifications("vpc-endpoint", ps.name),
          client_token: ps.id,
        }).and_call_original
        expect { nx.create_guardduty_endpoint }.to hop("wait")
      end

      it "skips creation when the endpoint already exists" do
        client.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [{vpc_endpoint_id: "vpce-existing"}])
        expect(client).not_to receive(:create_vpc_endpoint)
        expect { nx.create_guardduty_endpoint }.to hop("wait")
      end
    end
  end

  describe "#wait" do
    it "increments update_firewall_rules on vms if update_firewall_rules is set" do
      nx.incr_update_firewall_rules
      vm = create_hosted_vm(ps.project, ps, "vm1")
      expect { nx.wait }.to nap(60 * 60 * 24 * 365)
      expect(vm.update_firewall_rules_set?).to be true
      expect(ps.update_firewall_rules_set?).to be false
    end
  end

  describe "#destroy" do
    before {
      allow(Clog).to receive(:emit).and_call_original
      client.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [])
      client.stub_responses(:describe_security_groups, security_groups: [
        {group_id: "sg-default", group_name: "default"},
        {group_id: "sg-0123456789abcdefg", group_name: "aws-us-west-2-#{ps.ubid}-user"},
      ])
    }

    it "extends deadline if a vm prevents destroy" do
      vm = create_hosted_vm(ps.project, ps, "vm1")
      vm.incr_prevent_destroy

      expect { nx.destroy }.to nap(5)
      expect(Time.new(nx.strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 10 * 60)
      expect(nx.strand.stack.first.fetch("deadline_target")).to be_nil
    end

    it "fails if there are active resources" do
      vm = create_hosted_vm(ps.project, ps, "vm1")
      create_hosted_vm(ps.project, ps, "vm2")
      vm.user_nic.update(vm_id: nil)
      expect(Clog).to receive(:emit).with("Cannot destroy subnet with active nics, first clean up the attached resources", instance_of(PrivateSubnet)).and_call_original

      expect { nx.destroy }.to nap(5)
    end

    it "raises destroy on private link services once and naps until they are gone" do
      pls = PrivateLinkService.create(name: "pl", project_id: ps.project_id, location_id: ps.location_id, private_subnet_id: ps.id)
      Strand.create_with_id(pls, prog: "Vnet::Aws::PrivateLinkServiceNexus", label: "wait")
      expect(Clog).to receive(:emit).with("Cannot destroy subnet with private link services, waiting for them to be destroyed", instance_of(PrivateSubnet)).twice.and_call_original

      expect { nx.destroy }.to nap(5)
      expect(pls.destroy_set?).to be true

      expect { nx.destroy }.to nap(5)
      expect(Semaphore.where(strand_id: pls.id, name: "destroy").count).to eq 1
    end

    it "does not raise destroy again on a service already tearing down" do
      pls = PrivateLinkService.create(name: "pl", project_id: ps.project_id, location_id: ps.location_id, private_subnet_id: ps.id)
      Strand.create_with_id(pls, prog: "Vnet::Aws::PrivateLinkServiceNexus", label: "delete_nlb")
      Semaphore.incr(pls.id, "destroying")
      expect(Clog).to receive(:emit).with("Cannot destroy subnet with private link services, waiting for them to be destroyed", instance_of(PrivateSubnet)).and_call_original

      expect { nx.destroy }.to nap(5)
      expect(Semaphore.where(strand_id: pls.id, name: "destroy").count).to eq 0
    end

    describe "with VPC peerings" do
      let(:waiting_msg) { "Cannot destroy subnet with VPC peerings, waiting for them to be destroyed" }

      def peering(peer_vpc_id, subnet = ps)
        Prog::Vnet::VpcPeeringNexus.assemble(subnet, peer_account_id: "111122223333", peer_vpc_id:, aws: {peer_region: "us-west-2"}).subject
      end

      def semaphore_names(vp)
        Semaphore.where(strand_id: vp.id).select_order_map(:name)
      end

      it "sets destroy on its VPC peerings once and naps until they are gone" do
        vp = peering("vpc-0bbbbbbbbbbbbbbbb")
        other_ps = Prog::Vnet::SubnetNexus.assemble(ps.project_id, name: "other-ps", location_id: ps.location_id).subject
        other_vp = peering("vpc-0dddddddddddddddd", other_ps)
        expect(Clog).to receive(:emit).with(waiting_msg, instance_of(PrivateSubnet)).twice.and_call_original

        expect { nx.destroy }.to nap(5)
          .and change { semaphore_names(vp) }.from([]).to(["destroy"])
        expect { nx.destroy }.to nap(5)
          .and not_change { semaphore_names(vp) }
        expect(frame_value(nx, "deadline_at")).to be_nil

        vp.destroy
        expect { nx.destroy }.to hop("delete_internet_gateway")
        expect(semaphore_names(other_vp)).to eq []
      end

      it "does not set destroy on a VPC peering already being destroyed" do
        destroying = peering("vpc-0bbbbbbbbbbbbbbbb")
        destroying.incr_destroying
        vp = peering("vpc-0cccccccccccccccc")
        expect(Clog).to receive(:emit).with(waiting_msg, instance_of(PrivateSubnet)).and_call_original

        expect { nx.destroy }.to nap(5)
          .and change { semaphore_names(vp) }.from([]).to(["destroy"])
        expect(semaphore_names(destroying)).to eq ["destroying"]
      end
    end

    it "hops to finish if aws resource not exists" do
      aws_resource.destroy
      nx.private_subnet.reload
      expect { nx.destroy }.to hop("finish")
    end

    it "hops to finish without calling AWS if vpc was never created" do
      aws_resource.update(vpc_id: nil)
      expect(client).not_to receive(:describe_vpc_endpoints)
      expect(client).not_to receive(:describe_security_groups)
      expect { nx.destroy }.to hop("finish")
    end

    it "deletes every non-default security group in the vpc and hops to delete_internet_gateway" do
      client.stub_responses(:describe_security_groups, security_groups: [
        {group_id: "sg-default", group_name: "default"},
        {group_id: "sg-user", group_name: "aws-us-west-2-#{ps.ubid}-user"},
        {group_id: "sg-mgmt", group_name: "aws-us-west-2-#{ps.ubid}-mgmt"},
        {group_id: "sg-guardduty", group_name: "GuardDutyManagedSecurityGroup-vpc-0123456789abcdefg"},
      ])
      client.stub_responses(:delete_security_group)
      expect(client).to receive(:describe_security_groups).with({filters: [{name: "vpc-id", values: ["vpc-0123456789abcdefg"]}]}).and_call_original
      expect(client).to receive(:delete_security_group).with({group_id: "sg-user"}).and_call_original
      expect(client).to receive(:delete_security_group).with({group_id: "sg-mgmt"}).and_call_original
      expect(client).to receive(:delete_security_group).with({group_id: "sg-guardduty"}).and_call_original
      expect(client).not_to receive(:delete_security_group).with({group_id: "sg-default"})
      expect { nx.destroy }.to hop("delete_internet_gateway")
    end

    it "deletes the guardduty endpoint before the security group when present" do
      client.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [{vpc_endpoint_id: "vpce-0123456789abcdefg"}])
      client.stub_responses(:delete_vpc_endpoints)
      client.stub_responses(:delete_security_group)
      expect(client).to receive(:delete_vpc_endpoints).with({vpc_endpoint_ids: ["vpce-0123456789abcdefg"]}).and_call_original
      expect { nx.destroy }.to hop("delete_internet_gateway")
    end

    it "naps if security group is in use" do
      client.stub_responses(:delete_security_group, Aws::EC2::Errors::DependencyViolation.new(nil, "resource sg-0123456789abcdefg has a dependent object"))
      expect(Clog).to receive(:emit).with("Security group is in use", instance_of(Hash)).and_call_original
      expect { nx.destroy }.to nap(5)
    end

    it "raises an error if security group could not be deleted" do
      client.stub_responses(:delete_security_group, Aws::EC2::Errors::DependencyViolation.new(nil, "Unrelated error"))
      expect { nx.destroy }.to raise_error(Aws::EC2::Errors::DependencyViolation, "Unrelated error")
    end

    it "hops to delete_internet_gateway if security group is not found" do
      client.stub_responses(:delete_security_group, Aws::EC2::Errors::InvalidGroupNotFound.new(nil, nil))
      expect { nx.destroy }.to hop("delete_internet_gateway")
    end

    describe "#delete_internet_gateway" do
      it "deletes the internet gateway and hops to delete_az_subnets" do
        client.stub_responses(:delete_internet_gateway)
        client.stub_responses(:detach_internet_gateway)
        expect(client).to receive(:delete_internet_gateway).with({internet_gateway_id: "igw-0123456789abcdefg"}).and_call_original
        expect(client).to receive(:detach_internet_gateway).with({internet_gateway_id: "igw-0123456789abcdefg", vpc_id: "vpc-0123456789abcdefg"}).and_call_original
        expect { nx.delete_internet_gateway }.to hop("delete_az_subnets")
      end

      it "hops to delete_az_subnets if internet gateway is not found" do
        client.stub_responses(:delete_internet_gateway, Aws::EC2::Errors::InvalidInternetGatewayIDNotFound.new(nil, nil))
        client.stub_responses(:detach_internet_gateway)
        expect { nx.delete_internet_gateway }.to hop("delete_az_subnets")
      end
    end

    describe "#delete_az_subnets" do
      it "deletes all aws subnets from AWS and hops to delete_vpc" do
        client.stub_responses(:delete_subnet)
        expect(client).to receive(:delete_subnet).with({subnet_id: "subnet-0123456789abcdefg"}).and_call_original
        aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).first
        expect { nx.delete_az_subnets }.to hop("delete_vpc")
        # DB records are kept — cleaned up via CASCADE in #finish
        expect(AwsSubnet[aws_subnet.id]).not_to be_nil
      end

      it "hops to delete_vpc if no subnets exist" do
        AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).destroy
        expect { nx.delete_az_subnets }.to hop("delete_vpc")
      end

      it "continues if subnet not found in AWS" do
        client.stub_responses(:delete_subnet, Aws::EC2::Errors::InvalidSubnetIDNotFound.new(nil, nil))
        aws_subnet = AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).first
        expect { nx.delete_az_subnets }.to hop("delete_vpc")
        expect(AwsSubnet[aws_subnet.id]).not_to be_nil
      end

      it "handles subnets without subnet_id via ignore_invalid_id" do
        AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).update(subnet_id: nil)
        client.stub_responses(:delete_subnet)
        expect { nx.delete_az_subnets }.to hop("delete_vpc")
        expect(AwsSubnet.where(private_subnet_aws_resource_id: aws_resource.id).count).to eq(1)
      end
    end

    describe "#delete_vpc" do
      it "deletes the vpc" do
        client.stub_responses(:delete_vpc)
        expect(client).to receive(:delete_vpc).with({vpc_id: "vpc-0123456789abcdefg"}).and_call_original
        expect { nx.delete_vpc }.to hop("finish")
      end

      it "hops if vpc is not found" do
        client.stub_responses(:delete_vpc, Aws::EC2::Errors::InvalidVpcIDNotFound.new(nil, nil))
        expect { nx.delete_vpc }.to hop("finish")
      end

      it "hops without calling AWS when vpc was never created" do
        aws_resource.update(vpc_id: nil)
        expect(client).not_to receive(:delete_vpc)
        expect { nx.delete_vpc }.to hop("finish")
      end

      describe "when the vpc has dependencies" do
        let(:inbound_query) {
          {filters: [
            {name: "accepter-vpc-info.vpc-id", values: ["vpc-0123456789abcdefg"]},
            {name: "status-code", values: ["pending-acceptance"]},
          ]}
        }

        before do
          client.stub_responses(:delete_vpc, Aws::EC2::Errors::DependencyViolation.new(nil, "VPC has dependencies"))
          expect(Clog).to receive(:emit).with("VPC has dependencies, retrying subnet cleanup", instance_of(Hash)).and_call_original
          expect(client).to receive(:describe_vpc_peering_connections).with(inbound_query).and_call_original
        end

        def stub_inbound_requests(*ids)
          client.stub_responses(:describe_vpc_peering_connections, vpc_peering_connections: ids.map { {vpc_peering_connection_id: it} })
        end

        it "raises DependencyViolation for strand retry" do
          stub_inbound_requests
          expect(client).not_to receive(:reject_vpc_peering_connection)
          expect { nx.delete_vpc }.to raise_error(Aws::EC2::Errors::DependencyViolation)
        end

        it "rejects inbound pending peering requests and naps" do
          stub_inbound_requests("pcx-0inbound000000001", "pcx-0inbound000000002")
          expect(client).to receive(:reject_vpc_peering_connection).with({vpc_peering_connection_id: "pcx-0inbound000000001"}).and_call_original
          expect(client).to receive(:reject_vpc_peering_connection).with({vpc_peering_connection_id: "pcx-0inbound000000002"}).and_call_original
          expect { nx.delete_vpc }.to nap(5)
        end

        it "naps when an inbound request has already left pending acceptance" do
          stub_inbound_requests("pcx-0inbound000000001", "pcx-0inbound000000002")
          client.stub_responses(:reject_vpc_peering_connection, Aws::EC2::Errors::InvalidStateTransition.new(nil, "Invalid state transition for pcx-0inbound000000001"), {})
          expect(client).to receive(:reject_vpc_peering_connection).with({vpc_peering_connection_id: "pcx-0inbound000000001"}).and_call_original
          expect(client).to receive(:reject_vpc_peering_connection).with({vpc_peering_connection_id: "pcx-0inbound000000002"}).and_call_original
          expect { nx.delete_vpc }.to nap(5)
        end

        it "raises other errors from rejecting an inbound request" do
          stub_inbound_requests("pcx-0inbound000000001")
          client.stub_responses(:reject_vpc_peering_connection, Aws::EC2::Errors::UnauthorizedOperation.new(nil, "not authorized"))
          expect(client).to receive(:reject_vpc_peering_connection).with({vpc_peering_connection_id: "pcx-0inbound000000001"}).and_call_original
          expect { nx.delete_vpc }.to raise_error(Aws::EC2::Errors::UnauthorizedOperation)
        end
      end
    end

    describe "#finish" do
      it "naps if there are nics" do
        create_hosted_vm(ps.project, ps, "vm1")
        expect { nx.finish }.to nap(5)
      end

      it "pops after destroying resources" do
        expect { nx.finish }.to exit({"msg" => "vpc destroyed"})
        expect(ps.exists?).to be false
        expect(aws_resource.exists?).to be false
      end

      it "pops even aws resource not exists" do
        aws_resource.destroy
        nx.private_subnet.reload
        expect(aws_resource.exists?).to be false
        expect { nx.finish }.to exit({"msg" => "vpc destroyed"})
        expect(ps.exists?).to be false
      end
    end
  end

  describe "run-through" do
    let(:transactions) { [] }
    let(:recorded_calls) { [] }

    before do
      allow(Prog::Base).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        transactions << true
        m.call(**kwargs, &block)
      end
    end

    def stub_and_record(operation, response)
      client.stub_responses(operation, ->(_) {
        recorded_calls << [operation, transactions.any?]
        response
      })
    end

    it "calls AWS in create_route_table before opening the transaction and writes inside it" do
      aws_resource.update(internet_gateway_id: nil, route_table_id: nil)
      st = ps.strand.update(label: "create_route_table")
      stub_and_record(:describe_route_tables, {route_tables: [{route_table_id: "rtb-0123456789abcdefg", associations: []}]})
      stub_and_record(:describe_internet_gateways, {internet_gateways: []})
      stub_and_record(:create_internet_gateway, {internet_gateway: {internet_gateway_id: "igw-0123456789abcdefg"}})
      stub_and_record(:attach_internet_gateway, {})
      stub_and_record(:create_route, {})

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(recorded_calls.map(&:first)).to eq([:describe_route_tables, :describe_internet_gateways, :create_internet_gateway, :attach_internet_gateway, :create_route, :create_route])
      expect(recorded_calls.map(&:last)).to eq([false, false, false, false, false, false])
      expect(transactions).not_to be_empty
      expect(aws_resource.reload.route_table_id).to eq("rtb-0123456789abcdefg")
      expect(aws_resource.internet_gateway_id).to eq("igw-0123456789abcdefg")
      expect(st.reload.label).to eq("create_az_subnets")
    end

    it "calls AWS in wait_vpc_created before opening the transaction and writes inside it" do
      st = ps.strand.update(label: "wait_vpc_created")
      stub_and_record(:describe_vpcs, {vpcs: [{state: "available", vpc_id: "vpc-0123456789abcdefg"}]})
      stub_and_record(:modify_vpc_attribute, {})
      stub_and_record(:create_security_group, {group_id: "sg-single"})
      stub_and_record(:authorize_security_group_ingress, {})
      stub_and_record(:describe_security_groups, {security_groups: [{
        group_id: "sg-default",
        group_name: "default",
        ip_permissions: [{ip_protocol: "-1", user_id_group_pairs: [{group_id: "sg-default"}]}],
        ip_permissions_egress: [{ip_protocol: "-1", ip_ranges: [{cidr_ip: "0.0.0.0/0"}]}],
      }]})
      stub_and_record(:revoke_security_group_ingress, {})
      stub_and_record(:revoke_security_group_egress, {})

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(recorded_calls.map(&:first)).to include(:describe_vpcs, :modify_vpc_attribute, :create_security_group, :authorize_security_group_ingress, :describe_security_groups, :revoke_security_group_ingress, :revoke_security_group_egress)
      expect(recorded_calls.map(&:last)).to all(be false)
      expect(transactions).not_to be_empty
      expect(aws_resource.reload.user_security_group_id).to eq("sg-single")
      expect(st.reload.label).to eq("create_route_table")
    end
  end
end

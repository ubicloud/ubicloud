# frozen_string_literal: true

RSpec.describe Prog::Vnet::SubnetNexus do
  subject(:nx) {
    described_class.new(st)
  }

  let(:st) { Strand.new }
  let(:prj) { Project.create(name: "default") }
  let(:ps) {
    PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64",
      net4: "1.1.1.0/26", state: "waiting", project_id: prj.id)
  }

  let(:ps2) {
    PrivateSubnet.create(name: "ps2", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fcc::/64",
      net4: "1.1.1.128/26", state: "waiting", project_id: prj.id)
  }

  before do
    nx.instance_variable_set(:@private_subnet, ps)
  end

  describe ".until_random_ip" do
    it "raises if no ip is found by the block after 1000 iterations" do
      i = 0
      expect {
        described_class.until_random_ip("bad") do
          i += 1
          nil
        end
      }.to raise_error RuntimeError, "bad"
      expect(i).to eq 1000
    end

    it "returns first ip found by block" do
      ips = [nil, nil, "1.2.3.4", "1.2.3.5"]
      ip = described_class.until_random_ip("bad") { ips.shift }
      expect(ip).to eq "1.2.3.4"
      expect(ips).to eq ["1.2.3.5"]
    end
  end

  describe ".assemble" do
    it "fails if project doesn't exist" do
      expect {
        described_class.assemble(nil)
      }.to raise_error RuntimeError, "No existing project"
    end

    it "fails if location doesn't exist" do
      expect {
        described_class.assemble(prj.id, location_id: nil)
      }.to raise_error RuntimeError, "No existing location"
    end

    it "uses ipv6_addr if passed and creates entities" do
      expect(described_class).to receive(:random_private_ipv4).and_return("10.0.0.0/26")
      ps = described_class.assemble(
        prj.id,
        name: "default-ps",
        location_id: Location::HETZNER_FSN1_ID,
        ipv6_range: "fd10:9b0b:6b4b:8fbb::/64",
      )

      expect(ps.subject.net6.to_s).to eq("fd10:9b0b:6b4b:8fbb::/64")
    end

    it "uses ipv4_addr if passed and creates entities" do
      expect(described_class).to receive(:random_private_ipv6).and_return("fd10:9b0b:6b4b:8fbb::/64")
      ps = described_class.assemble(
        prj.id,
        name: "default-ps",
        location_id: Location::HETZNER_FSN1_ID,
        ipv4_range: "10.0.0.0/26",
      )

      expect(ps.subject.net4.to_s).to eq("10.0.0.0/26")
    end

    it "gives each NIC a /32 by default" do
      ps = described_class.assemble(prj.id, ipv4_range: "10.0.0.0/20")
      expect(ps.subject.nic_ipv4_prefix_len).to eq(32)
    end

    it "uses nic_ipv4_prefix_len if passed" do
      ps = described_class.assemble(prj.id, ipv4_range: "10.0.0.0/16", nic_ipv4_prefix_len: 24)
      expect(ps.subject.nic_ipv4_prefix_len).to eq(24)
    end

    it "fails if nic_ipv4_prefix_len is not 32 outside metal locations" do
      loc = Location.create(name: "us-west-2", provider: "aws", project_id: prj.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
      expect(described_class).not_to receive(:random_private_ipv4)
      expect {
        described_class.assemble(prj.id, location_id: loc.id, nic_ipv4_prefix_len: 24)
      }.to raise_error RuntimeError, "Only metal locations support a nic_ipv4_prefix_len other than 32"
    end

    it "uses the given id and names the subnet after it" do
      id = PrivateSubnet.generate_uuid
      ps = described_class.assemble(prj.id, id:).subject
      expect(ps.id).to eq(id)
      expect(ps.name).to eq(ps.ubid[0..7])
    end

    it "creates a kernel subnet when the project flag is unset" do
      Location[Location::HETZNER_FSN1_ID].update(vpp_subnets: true)
      ps = described_class.assemble(prj.id)
      expect(ps.subject.vpp).to be false
    end

    it "creates a kernel subnet when the location switch is off" do
      prj.set_ff_vpp_subnets(true)
      ps = described_class.assemble(prj.id)
      expect(ps.subject.vpp).to be false
    end

    it "creates a VPP subnet when the project flag and the location switch are on" do
      prj.set_ff_vpp_subnets(true)
      Location[Location::HETZNER_FSN1_ID].update(vpp_subnets: true)
      ps = described_class.assemble(prj.id)
      expect(ps.subject.vpp).to be true
    end

    it "uses firewall if provided" do
      fw = Firewall.create(name: "default-firewall", location_id: Location::HETZNER_FSN1_ID, project_id: prj.id)
      ps = described_class.assemble(prj.id, firewall_id: fw.id)
      expect(ps.subject.firewalls.count).to eq(1)
      expect(ps.subject.firewalls.first).to eq(fw)
    end

    it "fails if provided firewall does not exist" do
      expect {
        described_class.assemble(prj.id, firewall_id: "550e8400-e29b-41d4-a716-446655440000")
      }.to raise_error RuntimeError, "Firewall with id 550e8400-e29b-41d4-a716-446655440000 and location hetzner-fsn1 does not exist"
    end

    it "fails if firewall is not in the project" do
      fw = Firewall.create(name: "default-firewall", location_id: Location::HETZNER_FSN1_ID, project_id: Project.create(name: "t2").id)
      expect {
        described_class.assemble(prj.id, firewall_id: fw.id)
      }.to raise_error RuntimeError, "Firewall with id #{fw.id} and location hetzner-fsn1 does not exist"
    end

    it "fails if both allow_only_ssh and firewall_id are specified" do
      fw = Firewall.create(name: "default-firewall", location_id: Location::HETZNER_FSN1_ID, project_id: prj.id)
      expect {
        described_class.assemble(prj.id, firewall_id: fw.id, allow_only_ssh: true)
      }.to raise_error RuntimeError, "Cannot specify both allow_only_ssh and firewall_id"
    end
  end

  describe ".random_private_ipv4" do
    it "returns a random private ipv4 range" do
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], prj)).to be_a NetAddr::IPv4Net
    end

    it "finds a new subnet if the one it found is taken" do
      expect(PrivateSubnet).to receive(:random_subnet).and_return("10.0.0.0/8").at_least(:once)
      project = Project.create(name: "test-project")
      described_class.assemble(project.id, location_id: Location::HETZNER_FSN1_ID, name: "test-subnet", ipv4_range: "10.0.0.128/26")
      allow(SecureRandom).to receive(:random_number).with(2**(26 - 8) - 1).and_return(1, 2)
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project).to_s).to eq("10.0.0.192/26")
    end

    it "finds a new subnet if the one it found is inside a larger subnet" do
      expect(PrivateSubnet).to receive(:random_subnet).with(26).and_return("192.168.0.0/16", "10.0.0.0/8")
      project = Project.create(name: "test-project")
      taken = described_class.assemble(project.id, location_id: Location::HETZNER_FSN1_ID, name: "test-subnet", ipv4_range: "192.168.0.0/16").subject
      expect(SecureRandom).to receive(:random_number).with(2**(26 - 16) - 1).and_return(1)
      expect(SecureRandom).to receive(:random_number).with(2**(26 - 8) - 1).and_return(1)
      expect(Clog).to receive(:emit).with("Selected IPv4 subnet 192.168.0.128/26 overlaps #{taken.ubid}").and_call_original
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project).to_s).to eq("10.0.0.128/26")
    end

    it "finds a new subnet if the one it found contains a smaller subnet" do
      expect(PrivateSubnet).to receive(:random_subnet).with(16).twice.and_return("10.0.0.0/8")
      project = Project.create(name: "test-project")
      taken = described_class.assemble(project.id, location_id: Location::HETZNER_FSN1_ID, name: "test-subnet", ipv4_range: "10.20.4.0/26").subject
      expect(SecureRandom).to receive(:random_number).with(2**(16 - 8) - 1).and_return(19, 20)
      expect(Clog).to receive(:emit).with("Selected IPv4 subnet 10.20.0.0/16 overlaps #{taken.ubid}").and_call_original
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 16).to_s).to eq("10.21.0.0/16")
    end

    it "finds a new subnet if the one it found is banned" do
      expect(PrivateSubnet).to receive(:random_subnet).and_return("172.16.0.0/16", "10.0.0.0/8")
      project = Project.create(name: "test-project")
      allow(SecureRandom).to receive(:random_number).with(2**(26 - 16) - 1).and_return(1)
      allow(SecureRandom).to receive(:random_number).with(2**(26 - 8) - 1).and_return(1)
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project).to_s).to eq("10.0.0.128/26")
    end

    it "does not pick the AWS default VPC range" do
      expect(PrivateSubnet).to receive(:random_subnet).with(16).and_return("172.16.0.0/12", "10.0.0.0/8")
      project = Project.create(name: "test-project")
      expect(SecureRandom).to receive(:random_number).with(2**(16 - 12) - 1).and_return(14)
      expect(SecureRandom).to receive(:random_number).with(2**(16 - 8) - 1).and_return(15)
      expect(Clog).to receive(:emit).with("Selected IPv4 subnet 172.31.0.0/16 is banned").and_call_original
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 16).to_s).to eq("10.16.0.0/16")
    end

    it "finds a new subnet if the initial range is smaller than the requested cidr range" do
      expect(PrivateSubnet).to receive(:random_subnet).and_return("172.16.0.0/16", "10.0.0.0/8")
      project = Project.create(name: "test-project")
      expect(SecureRandom).not_to receive(:random_number).with(2**(16 - 16) - 1)
      allow(SecureRandom).to receive(:random_number).with(2**(16 - 8) - 1).and_return(15)
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 16).to_s).to eq("10.16.0.0/16")
    end

    it "raises an error when invalid CIDR is given" do
      project = Project.create(name: "test-project")
      expect { described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 33) }.to raise_error(ArgumentError)
    end

    it "raises an error when no subnet is found" do
      project = Project.create(name: "test-project")
      expect { described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 8) }.to raise_error(RuntimeError, "No subnet found for cidr size 8")
    end

    it "filters out subnets that are smaller than the requested cidr size" do
      project = Project.create(name: "test-project")
      expect(SecureRandom).to receive(:random_number).with(2**(10 - 8) - 1).and_return(1)
      expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project, 10).to_s).to eq("10.128.0.0/10")
    end

    context "when ipv4_subnet_collision_check_disabled is set" do
      before do
        allow(Config).to receive(:ipv4_subnet_collision_check_disabled).and_return(true)
      end

      it "returns the selected subnet even if it is already taken" do
        expect(PrivateSubnet).to receive(:random_subnet).once.and_return("10.0.0.0/8")
        project = Project.create(name: "test-project")
        described_class.assemble(project.id, location_id: Location::HETZNER_FSN1_ID, name: "test-subnet", ipv4_range: "10.0.0.128/26")
        allow(SecureRandom).to receive(:random_number).with(2**(26 - 8) - 1).and_return(1)
        expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project).to_s).to eq("10.0.0.128/26")
      end

      it "still finds a new subnet if the one it found is banned" do
        expect(PrivateSubnet).to receive(:random_subnet).and_return("172.16.0.0/16", "10.0.0.0/8")
        project = Project.create(name: "test-project")
        allow(SecureRandom).to receive(:random_number).with(2**(26 - 16) - 1).and_return(1)
        allow(SecureRandom).to receive(:random_number).with(2**(26 - 8) - 1).and_return(1)
        expect(described_class.random_private_ipv4(Location[name: "hetzner-fsn1"], project).to_s).to eq("10.0.0.128/26")
      end
    end
  end

  describe ".create_aws_subnet_records" do
    let(:aws_location) {
      loc = Location.create(name: "us-west-2", provider: "aws", project_id: prj.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
      LocationCredentialAws.create_with_id(loc.id, access_key: "test-key", secret_key: "test-secret")
      loc
    }

    it "raises error when VPC is too small for even a single subnet" do
      # /30 VPC with ipv4_range_size=30 -> ipv4_prefix=min(38,28)=28
      # Can't fit a /28 subnet in a /30 VPC
      LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
      small_ps = PrivateSubnet.create(name: "small-ps", location_id: aws_location.id, net6: "fd10::/64", net4: "10.0.0.0/30", state: "waiting", project_id: prj.id)
      ps_aws_resource = PrivateSubnetAwsResource.create_with_id(small_ps.id)

      expect {
        described_class.create_aws_subnet_records(small_ps, ps_aws_resource, aws_location, 30)
      }.to raise_error("Not enough subnet space for even a single AZ. Use a range size <= 28")
    end

    it "skips AZs when VPC cannot fit all subnets" do
      # /26 VPC can fit 4 /28 subnets (indices 0-3)
      # Create 5 AZs - the 5th should be skipped with a log
      5.times do |i|
        LocationAz.create(location_id: aws_location.id, az: ("a".ord + i).chr, zone_id: "usw2-az#{i + 1}")
      end
      limited_ps = PrivateSubnet.create(name: "limited-ps", location_id: aws_location.id, net6: "fd10::/64", net4: "10.0.0.0/26", state: "waiting", project_id: prj.id)
      ps_aws_resource = PrivateSubnetAwsResource.create_with_id(limited_ps.id)

      described_class.create_aws_subnet_records(limited_ps, ps_aws_resource, aws_location, 26)

      # Should have created 4 subnets, not 5
      expect(AwsSubnet.where(private_subnet_aws_resource_id: ps_aws_resource.id).count).to eq(4)
    end

    it "creates AZ subnets of the given size" do
      LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
      LocationAz.create(location_id: aws_location.id, az: "b", zone_id: "usw2-az2")

      ps = described_class.assemble(prj.id, location_id: aws_location.id, ipv4_range: "10.1.0.0/16", aws_subnet_ipv4_range_size: 20).subject

      expect(ps.private_subnet_aws_resource.aws_subnets_dataset.order(:ipv4_cidr).map { it.ipv4_cidr.to_s }).to eq(["10.1.0.0/20", "10.1.16.0/20"])
    end

    it "creates a kernel subnet in a non-metal location with the switch on" do
      LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
      aws_location.update(vpp_subnets: true)
      prj.set_ff_vpp_subnets(true)

      ps = described_class.assemble(prj.id, location_id: aws_location.id, ipv4_range: "10.1.0.0/16").subject

      expect(ps.vpp).to be false
    end

    def aws_subnet_cidrs_for(range, az_count)
      az_count.times { LocationAz.create(location_id: aws_location.id, az: ("a".ord + it).chr, zone_id: "usw2-az#{it + 1}") }
      ps = described_class.assemble(prj.id, location_id: aws_location.id, ipv4_range: range).subject
      ps.private_subnet_aws_resource.aws_subnets_dataset.order(:ipv4_cidr).map { it.ipv4_cidr.to_s }
    end

    it "splits a given range evenly across the AZs" do
      expect(aws_subnet_cidrs_for("10.1.0.0/20", 3)).to eq(["10.1.0.0/22", "10.1.4.0/22", "10.1.8.0/22"])
    end

    it "splits a given range into power of two sized AZ subnets" do
      expect(aws_subnet_cidrs_for("10.1.0.0/20", 6)).to eq(%w[10.1.0.0/23 10.1.2.0/23 10.1.4.0/23 10.1.6.0/23 10.1.8.0/23 10.1.10.0/23])
    end

    it "keeps a spare AZ slot when the AZ count is a power of two" do
      expect(aws_subnet_cidrs_for("10.1.0.0/20", 4)).to eq(%w[10.1.0.0/23 10.1.2.0/23 10.1.4.0/23 10.1.6.0/23])
    end

    it "keeps a spare AZ slot in a single AZ location" do
      expect(aws_subnet_cidrs_for("10.1.0.0/24", 1)).to eq(["10.1.0.0/25"])
    end

    it "takes the range size from a given range over a passed ipv4_range_size" do
      LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
      ps = described_class.assemble(prj.id, location_id: aws_location.id, ipv4_range: "10.1.0.0/20", ipv4_range_size: 16).subject
      expect(ps.private_subnet_aws_resource.aws_subnets_dataset.map { it.ipv4_cidr.to_s }).to eq(["10.1.0.0/21"])
    end

    it "does not split a given range below /28" do
      expect(aws_subnet_cidrs_for("10.1.0.0/26", 6)).to eq(%w[10.1.0.0/28 10.1.0.16/28 10.1.0.32/28 10.1.0.48/28])
    end
  end

  describe ".random_private_ipv6" do
    it "returns a random private ipv6 range" do
      expect(described_class.random_private_ipv6(Location[name: "hetzner-fsn1"], prj)).to be_a NetAddr::IPv6Net
    end

    it "finds a new subnet if the one it found is taken" do
      project = Project.create(name: "test-project")
      described_class.assemble(project.id, location_id: Location::HETZNER_FSN1_ID, name: "test-subnet", ipv6_range: "fd61:6161:6161:6161::/64")
      expect(SecureRandom).to receive(:bytes).with(7).and_return("a" * 7, "b" * 7)
      expect(described_class.random_private_ipv6(Location[name: "hetzner-fsn1"], project).to_s).to eq("fd62:6262:6262:6262::/64")
    end
  end
end

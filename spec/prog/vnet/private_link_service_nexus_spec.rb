# frozen_string_literal: true

RSpec.describe Prog::Vnet::PrivateLinkServiceNexus do
  let(:project) { Project.create(name: "test-prj") }

  let(:aws_location) do
    loc = Location.create(
      name: "us-west-2", provider: "aws", project_id: project.id,
      display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true,
    )
    LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    loc
  end

  let(:ps) { Prog::Vnet::SubnetNexus.assemble(project.id, name: "test-ps", location_id: aws_location.id).subject }
  let(:st) { assemble(name: "test-es", allowed_principals: ["arn:aws:iam::123456789012:root"]) }
  let(:pls) { st.subject }

  # Every keyword is required; these are the values the web form posts when
  # the user changes nothing.
  def assemble(**)
    described_class.assemble(
      project_id: project.id, private_subnet_id: ps.id, allowed_principals: [], postgres_resource_id: nil,
      ports: [[5432, 5432], [6432, 6432]], ip_address_type: "ipv4", aws_supported_regions: [], aws_allowed_vpc_endpoints: [], **,
    )
  end

  describe ".assemble" do
    it "fails without a private subnet" do
      expect { assemble(private_subnet_id: "00000000-0000-0000-0000-000000000000", name: "x") }.to raise_error("No existing private subnet")
    end

    it "fails outside AWS and GCP" do
      hetzner_ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "hetzner-ps", location_id: Location::HETZNER_FSN1_ID).subject
      expect { assemble(private_subnet_id: hetzner_ps.id, name: "x") }.to raise_error("Private link services are only supported on AWS and GCP")
      expect(PrivateLinkService.count).to eq 0
    end

    it "fails without ports" do
      expect { assemble(name: "x", ports: []) }.to raise_error("Private link service must have at least one port")
    end

    it "stores the IP address type" do
      expect(assemble(name: "dual", ip_address_type: "dual").subject.ip_address_type).to eq "dual"
    end

    it "fails with an invalid name" do
      expect { assemble(name: "Bad Name") }.to raise_error(Validation::ValidationFailed)
    end

    it "stores extra supported regions sorted and unique, without the home region, rejecting unknown ones" do
      pls = assemble(name: "regions", aws_supported_regions: ["us-east-1", "eu-west-1", "us-east-1", "us-west-2"]).subject
      expect(pls.private_link_service_aws_resource.supported_regions).to eq ["eu-west-1", "us-east-1"]
      expect { assemble(name: "bad", aws_supported_regions: ["mars-1"]) }.to raise_error("Unsupported AWS region for cross-region access")
    end

    it "creates the service, the given ports, the AWS companion rows and the AWS nexus strand in start" do
      expect(st.label).to eq "start"
      expect(st.prog).to eq "Vnet::Aws::PrivateLinkServiceNexus"
      expect(pls).to be_a(PrivateLinkService)
      expect(pls.private_subnet_id).to eq ps.id
      expect(pls.location).to eq aws_location
      expect(pls.allowed_principals).to eq ["arn:aws:iam::123456789012:root"]
      expect(pls.ports.map { [it.port, it.target_port] }.sort).to eq [[5432, 5432], [6432, 6432]]
      expect(pls.private_dns_name).to be_nil
      expect(pls.ip_address_type).to eq "ipv4"

      aws = pls.private_link_service_aws_resource
      expect(aws).to be_a(PrivateLinkServiceAwsResource)
      expect(aws.supported_regions).to eq []
      expect(aws.allowed_endpoints).to eq []
      expect(aws.nlb_arn).to be_nil
      expect(pls.ports.map { it.private_link_service_port_aws_resource }).to all(be_a(PrivateLinkServicePortAwsResource))
      expect(pls.ports.map { it.private_link_service_port_aws_resource.target_group_arn }).to eq [nil, nil]
    end

    it "stores custom ports and approved consumer endpoints" do
      pls = assemble(name: "custom", ports: [[15432, 5432]], aws_allowed_vpc_endpoints: [["vpce-b", "team b"], ["vpce-a", ""]]).subject
      expect(pls.ports.map { [it.port, it.target_port] }).to eq [[15432, 5432]]
      expect(pls.private_dns_name).to be_nil
      expect(pls.private_link_service_aws_resource.allowed_endpoints.map { [it.vpc_endpoint_id, it.description] }).to eq [["vpce-a", ""], ["vpce-b", "team b"]]
    end

    it "derives the private DNS name of a PostgreSQL-backed service from the resource once its zone is served" do
      allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
      pg = Prog::Postgres::PostgresResourceNexus.assemble(
        project_id: project.id, location_id: aws_location.id, name: "pg-aws",
        target_vm_size: "standard-2", target_storage_size_gib: 128, target_version: "16",
      ).subject
      pg.update(private_subnet_id: ps.id)

      zone = DnsZone.create(project_id: Config.postgres_service_project_id, name: pg.hostname_suffix)
      bare = assemble(name: "pg-es-bare", postgres_resource_id: pg.id).subject
      expect(bare.private_dns_name).to be_nil
      bare.update(postgres_resource_id: nil)

      server = DnsServer.create(name: "ns.#{pg.hostname_suffix}")
      zone.add_dns_server(server)
      server.add_vm(Prog::Vm::Nexus.assemble("k y", project.id, name: "dns-vm", private_subnet_id: ps.id, location_id: aws_location.id).subject)
      pls = assemble(name: "pg-es", postgres_resource_id: pg.id).subject
      expect(pls.private_dns_name).to eq "*.#{pg.ubid}.private.#{pg.hostname_suffix}"
    end
  end

  describe ".assemble on GCP" do
    let(:gcp_location) { Location[name: "gcp-us-central1"] }
    let(:service_project) { Project.create(name: "postgres-service") }
    let(:mgmt_subnet) {
      ps = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, project_id: service_project.id,
        location_id: gcp_location.id, net4: "100.64.0.0/20", net6: "fd1b:9793:dcef:cd0e::/64")
      Strand.create_with_id(ps, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
      ps
    }
    let(:pg) {
      mgmt_subnet
      project.set_ff_postgres_gcp_dual_nic(true)
      assemble_pg("pg-gcp")
    }
    let(:gcp_vpc) {
      vpc = GcpVpc.create(project_id: project.id, location_id: gcp_location.id, name: "ubicloud-vpc-test")
      vpc.add_private_subnet(pg.private_subnet)
      vpc
    }

    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
    end

    def assemble_pg(name)
      Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: gcp_location.id, name:,
        target_vm_size: "c4a-standard-lssd-4", target_storage_size_gib: 375).subject
    end

    def assemble_gcp(pg, **)
      assemble(name: "psc-1", private_subnet_id: pg.private_subnet_id, postgres_resource_id: pg.id, **)
    end

    def failure_details
      yield
      nil
    rescue Validation::ValidationFailed => ex
      ex.details
    end

    it "creates the service as dual-stack with its GCP companion row and the GCP nexus strand in start" do
      gcp_vpc
      st = assemble_gcp(pg, ip_address_type: "ipv4")
      expect(st.prog).to eq "Vnet::Gcp::PrivateLinkServiceNexus"
      expect(st.label).to eq "start"

      pls = st.subject
      expect(pls.location).to eq gcp_location
      expect(pls.private_subnet_id).to eq pg.private_subnet_id
      expect(pls.postgres_resource_id).to eq pg.id
      expect(pls.ip_address_type).to eq "dual"
      expect(pls.private_dns_name).to be_nil
      expect(pls.ports.map { [it.port, it.target_port] }).to eq [[5432, 5432], [6432, 6432]]
      expect(pls.private_link_service_aws_resource).to be_nil
      expect(PrivateLinkServicePortAwsResource.where(id: pls.ports.map(&:id)).count).to eq 0

      gcp = pls.private_link_service_gcp_resource
      prefix = "psc-#{pls.ubid[-20..]}"
      expect(gcp.gcp_vpc_id).to eq gcp_vpc.id
      expect(gcp.values.slice(:health_check_name, :backend_service_name, :forwarding_rule_name))
        .to eq(health_check_name: "#{prefix}-hc", backend_service_name: "#{prefix}-bs", forwarding_rule_name: "#{prefix}-fr")
      expect(gcp.service_attachment_uri).to be_nil
      expect(gcp.allowed_endpoints).to eq []
      expect(gcp.nat_subnets).to eq []
    end

    def serve_zone(pg)
      zone = DnsZone.create(project_id: service_project.id, name: pg.hostname_suffix)
      server = DnsServer.create(name: "ns.#{pg.hostname_suffix}")
      zone.add_dns_server(server)
      server.add_vm(Prog::Vm::Nexus.assemble("k y", project.id, name: "dns-vm").subject)
    end

    it "derives the private DNS name from a resource with v3 hostnames whose zone is served" do
      gcp_vpc
      serve_zone(pg)

      pls = assemble_gcp(pg).subject
      expect(pls.private_dns_name).to eq "*.#{pg.ubid}.private.#{pg.hostname_suffix}"
      gcp = pls.private_link_service_gcp_resource
      expect(gcp.domain_names).to eq ["#{pg.ubid}.private.#{pg.hostname_suffix}."]
      expect(gcp.private_dns_state).to eq "pending"
    end

    it "stores no private DNS name for a resource with v2 hostnames, even when its zone is served" do
      gcp_vpc
      pg.update(hostname_version: "v2")
      serve_zone(pg)

      expect(PrivateLinkService.default_private_dns_name(pg)).to eq "private.#{pg.name}.#{pg.ubid}.#{pg.hostname_suffix}"
      pls = assemble_gcp(pg).subject
      expect(pls.private_dns_name).to be_nil
      gcp = pls.private_link_service_gcp_resource
      expect(gcp.domain_names).to eq []
      expect(gcp.private_dns_state).to be_nil
    end

    it "needs a PostgreSQL resource" do
      gcp_ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "gcp-ps", location_id: gcp_location.id).subject
      expect(failure_details { assemble(name: "psc-1", private_subnet_id: gcp_ps.id) })
        .to eq("postgres_resource_id" => "A GCP service needs a PostgreSQL resource")
      expect(PrivateLinkService.count).to eq 0
    end

    it "needs a PostgreSQL resource with dual-NIC servers" do
      message = {"postgres_resource_id" => "The PostgreSQL resource must use dual-NIC servers"}
      single_nic_pg = assemble_pg("pg-single")
      expect(single_nic_pg.representative_server.vm.management_nic).to be_nil
      expect(failure_details { assemble_gcp(single_nic_pg) }).to eq message

      # A resource in the middle of its move to dual-NIC: one server still lacks the management NIC.
      gcp_vpc
      vm = Prog::Vm::Nexus.assemble_with_sshable(project.id, name: "pg-gcp-standby", location_id: gcp_location.id, private_subnet_id: pg.private_subnet_id,
        unix_user: "ubi", boot_image: "ubuntu-jammy", size: "c4a-standard-lssd-4", arch: "arm64").subject
      standby = PostgresServer.create(timeline_id: pg.representative_server.timeline_id, resource_id: pg.id, vm_id: vm.id,
        synchronization_status: "ready", timeline_access: "fetch", version: pg.target_version)
      expect(failure_details { assemble_gcp(pg) }).to eq message

      Prog::Vnet::NicNexus.assemble(mgmt_subnet.id, name: "pg-gcp-standby-mgmt-nic", is_management: true).subject.update(vm_id: standby.vm_id)
      expect(assemble_gcp(pg).subject.private_link_service_gcp_resource).not_to be_nil
    end

    it "does not remap ports" do
      gcp_vpc
      expect(failure_details { assemble_gcp(pg, ports: [[5432, 5432], [15432, 6432]]) })
        .to eq("ports" => "GCP does not remap ports: port and target port must be equal")
      expect(PrivateLinkService.count).to eq 0
    end

    it "exposes only the ports the project allows" do
      gcp_vpc
      expect(failure_details { assemble_gcp(pg, ports: [[5432, 5432], [22, 22], [8443, 8443]]) })
        .to eq("ports" => "Port 22, 8443 cannot be exposed; this project may expose: 5432, 6432")

      project.set_ff_private_link_service_gcp_allowed_ports([])
      expect(failure_details { assemble_gcp(pg, ports: [[5432, 5432]]) })
        .to eq("ports" => "Port 5432 cannot be exposed; this project may expose: none")
      expect(PrivateLinkService.count).to eq 0

      project.set_ff_private_link_service_gcp_allowed_ports([8443])
      expect(assemble_gcp(pg, ports: [[8443, 8443]]).subject.ports.map(&:target_port)).to eq [8443]
    end

    it "needs the private subnet to have its GCP VPC" do
      expect(failure_details { assemble_gcp(pg) }).to eq("postgres_resource_id" => "The private subnet of the PostgreSQL resource has no GCP VPC yet")
      expect(PrivateLinkService.count).to eq 0
    end
  end
end

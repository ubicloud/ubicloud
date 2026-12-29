# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe PrivateLinkServiceGcpNatSubnet do
  let(:project) { Project.create(name: "test-prj") }
  let(:location) {
    Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
      display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
  }
  let(:gcp_vpc) { GcpVpc.create(project_id: project.id, location_id: location.id, name: "ubicloud-vpc-test") }
  let(:gcp) {
    ps = PrivateSubnet.create(name: "ps-gcp", location_id: location.id, project_id: project.id, net4: "10.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64")
    pls = PrivateLinkService.create(project_id: project.id, location_id: location.id, private_subnet_id: ps.id, name: "psc-1")
    PrivateLinkServiceGcpResource.create_with_id(pls, gcp_vpc_id: gcp_vpc.id, **PrivateLinkServiceGcpResource.initial_names(pls.ubid))
  }

  def create_nat_subnet(cidr)
    described_class.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr:, name: described_class.name_for(gcp, cidr))
  end

  it "names a subnet after its service's prefix and its range" do
    expect(described_class.name_for(gcp, "100.16.2.0/23")).to eq "psc-#{gcp.ubid[-20..]}-nat-100-16-2-0-23"
  end

  it "gives the same name for a range read back from a row" do
    nat_subnet = create_nat_subnet("100.16.2.0/23").reload
    expect(nat_subnet.name).to eq "psc-#{gcp.ubid[-20..]}-nat-100-16-2-0-23"
    expect(described_class.name_for(gcp, nat_subnet.cidr)).to eq nat_subnet.name
    expect(nat_subnet.created).to be false
    expect(nat_subnet.private_link_service_gcp_resource).to eq gcp
  end

  it "has a range and a name of its own within the VPC" do
    create_nat_subnet("100.16.2.0/23")
    expect {
      described_class.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.16.2.0/23", name: "other-name")
    }.to raise_error(Sequel::ValidationFailed, "gcp_vpc_id and cidr is already taken")
    expect {
      described_class.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.16.4.0/23", name: described_class.name_for(gcp, "100.16.2.0/23"))
    }.to raise_error(Sequel::ValidationFailed, "gcp_vpc_id and name is already taken")
    expect(gcp.nat_subnets.map { it.cidr.to_s }).to eq ["100.16.2.0/23"]
  end
end

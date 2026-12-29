# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe PrivateLinkServiceGcpAllowedEndpoint do
  let(:project) { Project.create(name: "test-prj") }
  let(:location) {
    Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
      display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
  }
  let(:gcp) {
    ps = PrivateSubnet.create(name: "ps-gcp", location_id: location.id, project_id: project.id, net4: "10.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64")
    pls = PrivateLinkService.create(project_id: project.id, location_id: location.id, private_subnet_id: ps.id, name: "psc-1")
    vpc = GcpVpc.create(project_id: project.id, location_id: location.id, name: "ubicloud-vpc-test")
    PrivateLinkServiceGcpResource.create_with_id(pls, gcp_vpc_id: vpc.id, **PrivateLinkServiceGcpResource.initial_names(pls.ubid))
  }
  let(:endpoint) { "projects/consumer-project/regions/us-central1/forwardingRules/1673827880183912117" }

  def approve(position, **)
    described_class.create(private_link_service_gcp_resource_id: gcp.id, position:, **)
  end

  it "is managed in the list of its kind, matched from the start" do
    rows = [
      approve(0, kind: "endpoint", value: endpoint),
      approve(1, kind: "project", value: "consumer-project", connection_limit: 10),
      approve(2, kind: "network", value: "projects/consumer-project/global/networks/vpc", connection_limit: 10),
    ]
    expect(rows.map(&:way)).to eq %w[endpoint project network]
    expect(rows.map(&:matched?)).to eq [true, true, true]
    expect(rows.map(&:private_link_service_gcp_resource)).to eq [gcp, gcp, gcp]
    expect(rows.map { [it.connected, it.status, it.description] }.uniq).to eq [[false, nil, ""]]
  end

  it "is managed in the PSC connection IDs list when approved by one, unmatched until its endpoint is found" do
    row = approve(0, kind: "endpoint", psc_connection_id: "132500888008261634")
    expect(row.way).to eq "psc_connection"
    expect(row.matched?).to be false

    row.update(value: endpoint)
    expect(row.way).to eq "psc_connection"
    expect(row.matched?).to be true
  end

  it "is identified by a value or a PSC connection ID, each listed once per service" do
    approve(0, kind: "endpoint", value: endpoint, psc_connection_id: "1")
    expect { approve(1, kind: "endpoint") }.to raise_error(Sequel::ValidationFailed, "value and psc_connection_id is invalid")
    expect { approve(1, kind: "project", value: "consumer-project", psc_connection_id: "2") }.to raise_error(Sequel::ValidationFailed)
    expect { approve(1, kind: "endpoint", value: endpoint) }.to raise_error(Sequel::ValidationFailed, "private_link_service_gcp_resource_id and value is already taken")
    expect { approve(1, kind: "endpoint", psc_connection_id: "1") }.to raise_error(Sequel::ValidationFailed, "private_link_service_gcp_resource_id and psc_connection_id is already taken")
    expect(gcp.allowed_endpoints.map(&:position)).to eq [0]
  end
end

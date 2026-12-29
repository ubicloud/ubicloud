# frozen_string_literal: true

require_relative "spec_helper"
require "google/cloud/compute/v1"

RSpec.describe PrivateLinkServiceGcpResource do
  subject(:gcp) { described_class.create_with_id(pls, gcp_vpc_id: gcp_vpc.id, **described_class.initial_names(pls.ubid)) }

  let(:project) { Project.create(name: "test-prj") }
  let(:location) {
    Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
      display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
  }
  let(:gcp_vpc) { GcpVpc.create(project_id: project.id, location_id: location.id, name: "ubicloud-vpc-test") }
  let(:pls) {
    ps = PrivateSubnet.create(name: "ps-gcp", location_id: location.id, project_id: project.id, net4: "10.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64")
    pls = PrivateLinkService.create(project_id: project.id, location_id: location.id, private_subnet_id: ps.id, name: "psc-1")
    Strand.create_with_id(pls, prog: "Vnet::Gcp::PrivateLinkServiceNexus", label: "wait")
    pls
  }

  let(:endpoint_a) { "projects/consumer-a/regions/us-central1/forwardingRules/1111" }
  let(:endpoint_b) { "projects/consumer-b/regions/us-central1/forwardingRules/2222" }
  let(:network_a) { "projects/consumer-a/global/networks/vpc-a" }

  # Each list in its own order: the PSC connection IDs after the rest.
  def rows
    gcp.allowed_endpoints_dataset.order(:kind, Sequel.~(psc_connection_id: nil), :position).select_map([:kind, :position, :psc_connection_id, :value, :connection_limit, :connected, :status, :description])
  end

  # The accept list of the join, with the rows it changed saved as the prog saves them.
  def reconcile(connections)
    accepted, changed = gcp.reconcile_accept_list(connections)
    changed.each(&:save_changes)
    accepted
  end

  def update_permissions_count
    Semaphore.where(strand_id: pls.id, name: "update_permissions").count
  end

  def connection(psc_connection_id, endpoint, status: "ACCEPTED", consumer_network: "", by_name: false)
    url = described_class::COMPUTE_URL_PREFIX + endpoint
    Google::Cloud::Compute::V1::ServiceAttachmentConnectedEndpoint.new(
      psc_connection_id:, status:, consumer_network:,
      endpoint: url, endpoint_with_id: by_name ? "" : url,
    )
  end

  def failure_details
    yield
    nil
  rescue Validation::ValidationFailed => ex
    ex.details
  end

  describe "names" do
    it "derives the resource names from the last 20 characters of the ubid and stores them" do
      prefix = "psc-#{pls.ubid[-20..]}"
      expect(described_class.name_prefix_for(pls.ubid)).to eq prefix
      expect(described_class.initial_names(pls.ubid)).to eq(health_check_name: "#{prefix}-hc", backend_service_name: "#{prefix}-bs", forwarding_rule_name: "#{prefix}-fr")
      expect(gcp.name_prefix).to eq prefix
      expect(gcp.reload.values.slice(:health_check_name, :backend_service_name, :forwarding_rule_name)).to eq described_class.initial_names(pls.ubid)
    end

    it "shares the service's id and ubid" do
      expect(gcp.id).to eq pls.id
      expect(gcp.ubid).to eq pls.ubid
      expect(gcp.private_link_service).to eq pls
      expect(gcp.gcp_vpc).to eq gcp_vpc
      expect(pls.private_link_service_gcp_resource).to eq gcp
    end

    it "names the service attachment after the whole ubid until its URI is stored, then reads the name from the URI" do
      expect(gcp.service_attachment_name).to eq "psc-#{pls.ubid}"
      gcp.update(service_attachment_uri: "projects/p/regions/us-central1/serviceAttachments/older-name")
      expect(gcp.service_attachment_name).to eq "older-name"
    end
  end

  describe ".allowed_ports" do
    it "is PostgreSQL and PgBouncer when the project sets nothing" do
      expect(described_class.allowed_ports(project)).to eq [5432, 6432]
    end

    it "is the project's list, sorted and without repeats, and may be empty" do
      project.set_ff_private_link_service_gcp_allowed_ports([8443, 5432, 8443])
      expect(described_class.allowed_ports(project)).to eq [5432, 8443]

      project.set_ff_private_link_service_gcp_allowed_ports([])
      expect(described_class.allowed_ports(project)).to eq []
    end

    it "falls back to the default for anything but a list of port numbers" do
      [5432, "5432", ["5432"], [5432, 0], [65536], {"5432" => true}].each do |value|
        project.set_ff_private_link_service_gcp_allowed_ports(value)
        expect(described_class.allowed_ports(project)).to eq [5432, 6432]
      end
    end
  end

  describe "#exposed_ports" do
    it "is the service's target ports the project allows" do
      [5432, 6432, 22].each { PrivateLinkServicePort.create(private_link_service_id: pls.id, port: it, target_port: it) }
      expect(gcp.exposed_ports).to eq [5432, 6432]

      project.set_ff_private_link_service_gcp_allowed_ports([22, 6432])
      expect(described_class[gcp.id].exposed_ports).to eq [22, 6432]

      project.set_ff_private_link_service_gcp_allowed_ports([])
      expect(described_class[gcp.id].exposed_ports).to eq []
    end
  end

  describe "GCP access" do
    let(:credential) {
      LocationCredentialGcp.create_with_id(location,
        project_id: "test-gcp-project",
        service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
        credentials_json: "{}")
    }
    let(:service_attachments_client) { instance_double(Google::Cloud::Compute::V1::ServiceAttachments::Rest::Client) }

    before do
      credential
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(nil)
      allow(Google::Cloud::Compute::V1::ServiceAttachments::Rest::Client).to receive(:new).and_return(service_attachments_client)
    end

    it "reads the GCP project from the location's credential and the region from the location's name" do
      expect(gcp.credential).to eq credential
      expect(gcp.gcp_project_id).to eq "test-gcp-project"
      expect(gcp.gcp_region).to eq "us-central1"
    end

    it "fetches the service attachment by its name" do
      attachment = Google::Cloud::Compute::V1::ServiceAttachment.new(name: "psc-#{pls.ubid}", connection_preference: "ACCEPT_MANUAL")
      expect(service_attachments_client).to receive(:get)
        .with(project: "test-gcp-project", region: "us-central1", service_attachment: "psc-#{pls.ubid}").and_return(attachment)
      expect(gcp.fetch_service_attachment).to be attachment
    end

    it "has no service attachment when GCP does not know it" do
      gcp.update(service_attachment_uri: "projects/test-gcp-project/regions/us-central1/serviceAttachments/gone")
      expect(service_attachments_client).to receive(:get)
        .with(project: "test-gcp-project", region: "us-central1", service_attachment: "gone").and_raise(Google::Cloud::NotFoundError.new("not found"))
      expect(gcp.fetch_service_attachment).to be_nil
    end
  end

  describe "private DNS" do
    it "has no domain and no state for a service without a private DNS name" do
      expect(gcp.domain_names).to eq []
      expect(gcp.private_dns_state).to be_nil
    end

    it "gives the attachment the domain of the service's private DNS name and is active once the attachment exists" do
      pls.update(private_dns_name: "*.pgubid.private.c0.example.com")
      expect(gcp.domain_names).to eq ["pgubid.private.c0.example.com."]
      expect(gcp.private_dns_state).to eq "pending"

      gcp.update(service_attachment_uri: "projects/test-gcp-project/regions/us-central1/serviceAttachments/psc-1")
      expect(gcp.private_dns_state).to eq "active"
    end
  end

  describe "#update_consumer_access" do
    it "stores endpoints named by PSC connection ID and by ID path, in the order given, and asks for the permissions to be applied" do
      expect(gcp.consumer_kind).to be_nil

      gcp.update_consumer_access({
        "endpoint" => [[described_class::COMPUTE_URL_PREFIX + endpoint_b, " team b "], [" #{endpoint_a} ", ""], ["  ", "blank"]],
        "psc_connection" => [["222", "second"], ["111", nil]],
      })

      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_b, nil, false, nil, "team b"],
        ["endpoint", 1, nil, endpoint_a, nil, false, nil, ""],
        ["endpoint", 0, "222", nil, nil, false, nil, "second"],
        ["endpoint", 1, "111", nil, nil, false, nil, ""],
      ]
      expect(update_permissions_count).to eq 1
      expect(gcp.consumer_kind).to eq "endpoint"
      expect(gcp.allowed_by("endpoint").map(&:value)).to eq [endpoint_b, endpoint_a]
      expect(gcp.allowed_by("psc_connection").map(&:psc_connection_id)).to eq ["222", "111"]
      expect(gcp.allowed_by("project")).to eq []
      expect(gcp.accept_entries).to eq [[endpoint_b, nil], [endpoint_a, nil]]
      expect(gcp.accept_values).to eq [endpoint_b, endpoint_a]
    end

    it "replaces the lists given and leaves the others alone, keeping what was seen of the entries that stay" do
      gcp.update_consumer_access({"endpoint" => [[endpoint_a, "a"], [endpoint_b, "b"]], "psc_connection" => [["111", "one"], ["222", "two"]]})
      reconcile([
        connection(111, "projects/consumer-c/regions/us-central1/forwardingRules/3333", status: "PENDING"),
        connection(900, endpoint_a),
      ])

      gcp.update_consumer_access({"psc_connection" => [["333", "three"], ["111", "renamed"]]})
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_a, nil, true, "ACCEPTED", "a"],
        ["endpoint", 1, nil, endpoint_b, nil, false, nil, "b"],
        ["endpoint", 0, "333", nil, nil, false, nil, "three"],
        ["endpoint", 1, "111", "projects/consumer-c/regions/us-central1/forwardingRules/3333", nil, true, "PENDING", "renamed"],
      ]

      gcp.update_consumer_access({"endpoint" => [[endpoint_b, "b"], [endpoint_a, "kept"]]})
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_b, nil, false, nil, "b"],
        ["endpoint", 1, nil, endpoint_a, nil, true, "ACCEPTED", "kept"],
        ["endpoint", 0, "333", nil, nil, false, nil, "three"],
        ["endpoint", 1, "111", "projects/consumer-c/regions/us-central1/forwardingRules/3333", nil, true, "PENDING", "renamed"],
      ]
      expect(update_permissions_count).to eq 3
    end

    it "stores projects and networks with their connection limits, the default when none is given" do
      gcp.update_consumer_access({"project" => [["consumer-a", "25", "team a"], ["consumer-b", " ", ""], ["consumer-c", nil, nil]]})
      expect(rows).to eq [
        ["project", 0, nil, "consumer-a", 25, false, nil, "team a"],
        ["project", 1, nil, "consumer-b", 10, false, nil, ""],
        ["project", 2, nil, "consumer-c", 10, false, nil, ""],
      ]
      expect(gcp.consumer_kind).to eq "project"
      expect(gcp.accept_entries).to eq [["consumer-a", 25], ["consumer-b", 10], ["consumer-c", 10]]

      # Changes kind in one request by emptying the old kind's list.
      gcp.update_consumer_access({"project" => [], "network" => [[described_class::COMPUTE_URL_PREFIX + network_a, 1000, "net"]]})
      expect(rows).to eq [["network", 0, nil, network_a, 1000, false, nil, "net"]]
      expect(gcp.consumer_kind).to eq "network"
    end

    it "keeps what was seen of a project that stays in the list" do
      gcp.update_consumer_access({"project" => [["consumer-a", "5", "a"]]})
      reconcile([connection(1, endpoint_a)])
      gcp.update_consumer_access({"project" => [["consumer-b", "", "b"], ["consumer-a", "7", "a2"]]})
      expect(rows).to eq [
        ["project", 0, nil, "consumer-b", 10, false, nil, "b"],
        ["project", 1, nil, "consumer-a", 7, true, "1 accepted", "a2"],
      ]
    end

    it "refuses a way it does not know, under the caller's field when one is named" do
      message = "Consumers are accepted by: psc_connection, endpoint, project, network"
      expect(failure_details { gcp.update_consumer_access({"organization" => [["123", ""]]}) }).to eq("consumer_access" => message)
      expect(failure_details { gcp.update_consumer_access({"organization" => []}, keys: {"organization" => "organizations"}) }).to eq("organizations" => message)
      expect(rows).to eq []
      expect(update_permissions_count).to eq 0
    end

    it "refuses a second kind of consumer while another kind is approved" do
      gcp.update_consumer_access({"psc_connection" => [["111", ""]]})

      expect(failure_details { gcp.update_consumer_access({"endpoint" => [], "project" => [["consumer-a", "", ""]]}, keys: {"project" => "projects"}) })
        .to eq("projects" => "A service accepts consumers of one kind: PSC endpoints (by endpoint or PSC connection ID), projects or VPC networks. This one has PSC endpoints and PSC connection IDs, so projects cannot be added; empty the other lists first, or in the same request")
      expect(failure_details { gcp.update_consumer_access({"network" => [[network_a, "", ""]], "project" => [["consumer-a", "", ""]]}) })
        .to eq("consumer_access" => "A service accepts consumers of one kind: PSC endpoints (by endpoint or PSC connection ID), projects or VPC networks. This one has PSC endpoints and PSC connection IDs and VPC networks, so projects cannot be added; empty the other lists first, or in the same request")
      expect(rows).to eq [["endpoint", 0, "111", nil, nil, false, nil, ""]]
      expect(update_permissions_count).to eq 1
    end

    it "refuses more than 5000 entries" do
      entries = Array.new(5001) { ["consumer-#{it}", "", ""] }
      expect(failure_details { gcp.update_consumer_access({"project" => entries}) }).to eq("consumer_access" => "At most 5000 accepted entries")
      expect(failure_details { gcp.update_consumer_access({"project" => entries}, keys: {"project" => "projects"}) }).to eq("projects" => "At most 5000 accepted entries")
      expect(rows).to eq []
    end

    it "refuses a description of more than one line or 255 characters" do
      message = "A description is one line of at most 255 printable characters"
      expect(failure_details { gcp.update_consumer_access({"endpoint" => [[endpoint_a, "two\nlines"]]}) }).to eq("consumer_access" => message)
      expect(failure_details { gcp.update_consumer_access({"project" => [["consumer-a", "", "x" * 256]]}, keys: {"project" => "projects"}) }).to eq("projects" => message)
    end

    it "refuses PSC connection IDs that are not numbers or are repeated" do
      expect(failure_details { gcp.update_consumer_access({"psc_connection" => [["111", ""], ["abc", ""], [endpoint_a, ""]]}) })
        .to eq("consumer_access" => "A PSC connection ID is a number: abc, #{endpoint_a}")
      expect(failure_details { gcp.update_consumer_access({"psc_connection" => [["111", ""], ["222", ""], ["111", ""]]}, keys: {"psc_connection" => "psc_connection_ids"}) })
        .to eq("psc_connection_ids" => "Each PSC connection can be listed once; repeated: 111")
    end

    it "refuses endpoints given by PSC connection ID, by name, in another shape or twice" do
      by_name = "projects/consumer-a/regions/us-central1/forwardingRules/my-endpoint"
      expect(failure_details { gcp.update_consumer_access({"endpoint" => [["111", ""], [endpoint_a, ""], ["222", ""]]}) })
        .to eq("consumer_access" => "111, 222 is a PSC connection ID, not an endpoint; list it under PSC connection IDs or give the endpoint")
      expect(failure_details { gcp.update_consumer_access({"endpoint" => [[endpoint_a, ""], [by_name, ""]]}, keys: {"endpoint" => "endpoints"}) })
        .to eq("endpoints" => "Give the endpoint by its ID, as projects/<project>/regions/<region>/forwardingRules/<endpoint ID> (its selfLinkWithId), not by its name: #{by_name}")
      expect(failure_details { gcp.update_consumer_access({"endpoint" => [[endpoint_a, ""], ["consumer-a", ""]]}) })
        .to eq("consumer_access" => "Not a valid PSC endpoint: consumer-a")
      expect(failure_details { gcp.update_consumer_access({"endpoint" => [[endpoint_a, ""], [endpoint_b, ""], [endpoint_a, "again"]]}) })
        .to eq("consumer_access" => "Each PSC endpoint can be listed once; repeated: #{endpoint_a}")
    end

    it "refuses an endpoint already approved by its PSC connection ID" do
      gcp.update_consumer_access({"psc_connection" => [["111", ""]]})
      reconcile([connection(111, endpoint_a)])

      expect(failure_details { gcp.update_consumer_access({"endpoint" => [[endpoint_b, ""], [endpoint_a, ""]]}) })
        .to eq("consumer_access" => "Already approved by PSC connection ID 111: #{endpoint_a}")

      # Dropping the PSC connection ID in the same request frees the endpoint.
      gcp.update_consumer_access({"psc_connection" => [], "endpoint" => [[endpoint_a, "by path"]]})
      expect(rows).to eq [["endpoint", 0, nil, endpoint_a, nil, false, nil, "by path"]]
    end

    it "holds every part of an endpoint or network path to GCP's naming rules" do
      {
        "endpoint" => [
          "projects/123456789012/regions/us-central1/forwardingRules/1111",
          "projects/Consumer-A/regions/us-central1/forwardingRules/1111",
          "projects/consumer-a/regions/US-Central1/forwardingRules/1111",
          "projects/consumer-a/regions/us central1/forwardingRules/1111",
          "projects/consumer-a/regions/us-central1/forwardingRules/1111?x=1",
          "projects/consumer-a/regions/us-central1/forwardingRules/My_Endpoint",
          "projects/consumer-a/regions/us-central1/forwardingRules/#{"1" * 21}",
        ],
        "network" => [
          "projects/123456789012/global/networks/vpc-a",
          "projects/consumer-a/global/networks/VPC_A",
          "projects/consumer-a/global/networks/vpc-a-",
          "projects/consumer-a/global/networks/#{"a" * 64}",
          "projects/consumer-a/global/networks/vpc-a\nprojects/consumer-b/global/networks/vpc-b",
        ],
      }.each do |way, values|
        values.each do |value|
          entry = (way == "endpoint") ? [value, ""] : [value, "", ""]
          expect(failure_details { gcp.update_consumer_access({way => [entry]}) })
            .to eq("consumer_access" => "Not a valid #{described_class::CONSUMER_LABELS[way]}: #{value}")
        end
      end
      expect(rows).to eq []
    end

    it "takes an old project ID that starts with its organization's domain" do
      gcp.update_consumer_access({"project" => [["example.com:consumer-a", "", ""]]})
      expect(gcp.allowed_by("project").map(&:value)).to eq ["example.com:consumer-a"]

      gcp.update_consumer_access({"project" => [], "endpoint" => [["projects/example.com:consumer-a/regions/us-central1/forwardingRules/1111", ""]]})
      expect(gcp.allowed_by("endpoint").map(&:value)).to eq ["projects/example.com:consumer-a/regions/us-central1/forwardingRules/1111"]

      gcp.update_consumer_access({"endpoint" => [], "network" => [["projects/example.com:consumer-a/global/networks/vpc-a", "", ""]]})
      expect(gcp.allowed_by("network").map(&:value)).to eq ["projects/example.com:consumer-a/global/networks/vpc-a"]
    end

    it "refuses projects and networks that are malformed, repeated or have a connection limit outside 1 to 1000" do
      expect(failure_details { gcp.update_consumer_access({"project" => [["consumer-a", "", ""], ["Bad_Project", "", ""], ["123456789012", "", ""]]}) })
        .to eq("consumer_access" => "Not a valid project: Bad_Project, 123456789012")
      expect(failure_details { gcp.update_consumer_access({"network" => [["vpc-a", "", ""]]}, keys: {"network" => "networks"}) })
        .to eq("networks" => "Not a valid VPC network: vpc-a")
      expect(failure_details { gcp.update_consumer_access({"project" => [["consumer-a", "", ""], ["consumer-a", "5", ""]]}) })
        .to eq("consumer_access" => "Each project can be listed once; repeated: consumer-a")
      expect(failure_details { gcp.update_consumer_access({"network" => [[network_a, "", ""], [network_a, "", ""]]}) })
        .to eq("consumer_access" => "Each VPC network can be listed once; repeated: #{network_a}")
      ["0", "1001", "many", "1.5", -1].each do |limit|
        expect(failure_details { gcp.update_consumer_access({"project" => [["consumer-a", limit, ""]]}) })
          .to eq("consumer_access" => "Connection limit must be between 1 and 1000")
      end
      expect(rows).to eq []
      expect(update_permissions_count).to eq 0
    end
  end

  describe "#reconcile_accept_list" do
    it "sets what it finds on the rows without saving them and returns the rows it changed" do
      gcp.update_consumer_access({"endpoint" => [[endpoint_a, "a"], [endpoint_b, "b"]]})

      accepted, changed = gcp.reconcile_accept_list([connection(1, endpoint_a)])
      expect(accepted).to eq [endpoint_a]
      expect(changed.map { [it.value, it.connected, it.status] }).to eq [[endpoint_a, true, "ACCEPTED"]]
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_a, nil, false, nil, "a"],
        ["endpoint", 1, nil, endpoint_b, nil, false, nil, "b"],
      ]

      changed.each(&:save_changes)
      expect(rows.first).to eq ["endpoint", 0, nil, endpoint_a, nil, true, "ACCEPTED", "a"]
      expect(gcp.reconcile_accept_list([connection(1, endpoint_a)])).to eq [[endpoint_a], []]
    end

    it "accepts nothing and marks nothing connected without connections" do
      gcp.update_consumer_access({"endpoint" => [[endpoint_a, ""]], "psc_connection" => [["111", ""]]})
      expect(reconcile([])).to eq []
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_a, nil, false, nil, ""],
        ["endpoint", 0, "111", nil, nil, false, nil, ""],
      ]
    end

    it "accepts the connections of approved endpoints, by ID path or by name where GCP gives no ID, and leaves the others out" do
      gcp.update_consumer_access({"endpoint" => [[endpoint_b, "b"], [endpoint_a, "a"], ["projects/consumer-c/regions/us-central1/forwardingRules/3333", "c"]]})

      accepted = reconcile([
        connection(10, endpoint_b, status: "PENDING"),
        connection(11, endpoint_a, by_name: true),
        connection(12, "projects/stranger/regions/us-central1/forwardingRules/9999", status: "PENDING"),
      ])
      expect(accepted).to eq [endpoint_a, endpoint_b]
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_b, nil, true, "PENDING", "b"],
        ["endpoint", 1, nil, endpoint_a, nil, true, "ACCEPTED", "a"],
        ["endpoint", 2, nil, "projects/consumer-c/regions/us-central1/forwardingRules/3333", nil, false, nil, "c"],
      ]
      expect(gcp.approved_endpoints).to eq [
        {endpoint: endpoint_b, connected: true, status: "PENDING", description: "b"},
        {endpoint: endpoint_a, connected: true, status: "ACCEPTED", description: "a"},
        {endpoint: "projects/consumer-c/regions/us-central1/forwardingRules/3333", connected: false, status: nil, description: "c"},
      ]

      # A second reading that finds the same changes nothing; a connection that went away shows.
      expect(reconcile([connection(10, endpoint_b, status: "ACCEPTED"), connection(11, endpoint_a)])).to eq [endpoint_a, endpoint_b]
      expect(reconcile([connection(11, endpoint_a)])).to eq [endpoint_a]
      expect(gcp.approved_endpoints.map { it.values_at(:connected, :status) }).to eq [[false, nil], [true, "ACCEPTED"], [false, nil]]
    end

    it "stores the endpoint of a PSC connection ID once its connection is found and keeps it afterwards" do
      gcp.update_consumer_access({"psc_connection" => [["111", "one"], ["222", "two"]]})
      expect(gcp.approved_psc_connections).to eq [
        {psc_connection_id: "111", state: "unmatched", endpoint: nil, connected: false, status: nil, description: "one"},
        {psc_connection_id: "222", state: "unmatched", endpoint: nil, connected: false, status: nil, description: "two"},
      ]
      expect(gcp.accept_entries).to eq []

      expect(reconcile([connection(222, endpoint_b, status: "PENDING"), connection(333, endpoint_a)])).to eq [endpoint_b]
      expect(gcp.approved_psc_connections).to eq [
        {psc_connection_id: "111", state: "unmatched", endpoint: nil, connected: false, status: nil, description: "one"},
        {psc_connection_id: "222", state: "matched", endpoint: endpoint_b, connected: true, status: "PENDING", description: "two"},
      ]
      expect(gcp.accept_entries).to eq [[endpoint_b, nil]]
      expect(gcp.approved_endpoints).to eq []

      # Matched by its endpoint from now on, whatever PSC connection ID that endpoint comes back with.
      expect(reconcile([connection(444, endpoint_b)])).to eq [endpoint_b]
      expect(gcp.approved_psc_connections.last).to eq(psc_connection_id: "222", state: "matched", endpoint: endpoint_b, connected: true, status: "ACCEPTED", description: "two")

      expect(reconcile([])).to eq []
      expect(gcp.approved_psc_connections.last).to eq(psc_connection_id: "222", state: "matched", endpoint: endpoint_b, connected: false, status: nil, description: "two")
    end

    it "shows a PSC connection ID connected, without the endpoint another row already has" do
      gcp.update_consumer_access({"psc_connection" => [["111", ""], ["222", ""]], "endpoint" => [[endpoint_a, ""]]})

      expect(reconcile([connection(111, endpoint_a), connection(222, endpoint_b)])).to eq [endpoint_a, endpoint_b]
      expect(rows).to eq [
        ["endpoint", 0, nil, endpoint_a, nil, true, "ACCEPTED", ""],
        ["endpoint", 0, "111", nil, nil, true, "ACCEPTED", ""],
        ["endpoint", 1, "222", endpoint_b, nil, true, "ACCEPTED", ""],
      ]
    end

    it "accepts the connections from approved projects up to each limit, accepted ones first" do
      gcp.update_consumer_access({"project" => [["consumer-a", "2", "a"], ["consumer-b", "", "b"], ["consumer-c", "", "c"]]})
      a1, a2, a3 = (1..3).map { "projects/consumer-a/regions/us-central1/forwardingRules/#{it}00" }

      accepted = reconcile([
        connection(1, a1, status: "PENDING"),
        connection(2, a2, status: "PENDING"),
        connection(3, a3),
        connection(4, endpoint_b, status: "PENDING"),
        connection(5, "projects/stranger/regions/us-central1/forwardingRules/9999", status: "PENDING"),
      ])
      expect(accepted).to eq [a1, a3, endpoint_b]
      expect(gcp.approved_projects).to eq [
        {project: "consumer-a", connection_limit: 2, connected: true, status: "2 accepted", description: "a"},
        {project: "consumer-b", connection_limit: 10, connected: true, status: "1 accepted", description: "b"},
        {project: "consumer-c", connection_limit: 10, connected: false, status: nil, description: "c"},
      ]
      expect(gcp.approved_networks).to eq []
    end

    it "accepts the connections from approved networks up to each limit" do
      gcp.update_consumer_access({"network" => [[network_a, "1", "a"], ["projects/consumer-b/global/networks/vpc-b", "", "b"]]})
      network_url = described_class::COMPUTE_URL_PREFIX + network_a

      accepted = reconcile([
        connection(2, endpoint_b, consumer_network: network_url, status: "PENDING"),
        connection(1, endpoint_a, consumer_network: network_url, status: "PENDING"),
        connection(3, "projects/consumer-a/regions/us-central1/forwardingRules/3333", consumer_network: "#{network_url}-other"),
      ])
      expect(accepted).to eq [endpoint_a]
      expect(gcp.approved_networks).to eq [
        {network: network_a, connection_limit: 1, connected: true, status: "1 accepted", description: "a"},
        {network: "projects/consumer-b/global/networks/vpc-b", connection_limit: 10, connected: false, status: nil, description: "b"},
      ]
      expect(gcp.approved_projects).to eq []
    end
  end

  it "takes its NAT subnets and approved consumers with it when destroyed" do
    gcp.update_consumer_access({"endpoint" => [[endpoint_a, ""]]})
    PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.16.2.0/23", name: "nat-b")
    PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.16.0.0/23", name: "nat-a")
    expect(gcp.nat_subnets.map(&:name)).to eq ["nat-a", "nat-b"]

    gcp.destroy
    expect(PrivateLinkServiceGcpNatSubnet.where(private_link_service_gcp_resource_id: pls.id).count).to eq 0
    expect(PrivateLinkServiceGcpAllowedEndpoint.where(private_link_service_gcp_resource_id: pls.id).count).to eq 0
    expect(pls.reload.private_link_service_gcp_resource).to be_nil
  end
end

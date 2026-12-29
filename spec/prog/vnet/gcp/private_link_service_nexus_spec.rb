# frozen_string_literal: true

require "google/cloud/compute/v1"
require "google/apis/cloudresourcemanager_v3"
require "googleauth"

RSpec.describe Prog::Vnet::Gcp::PrivateLinkServiceNexus do
  subject(:nx) { described_class.new(st) }

  let(:v1) { Google::Cloud::Compute::V1 }
  let(:project) { Project.create(name: "test-gcp-psc") }
  let(:location) {
    loc = Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
      display_name: "GCP US Central 1", ui_name: "GCP US Central 1", visible: true)
    LocationCredentialGcp.create_with_id(loc,
      project_id: "test-gcp-project",
      service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
      credentials_json: "{}")
    %w[a b].each { LocationAz.create(location_id: loc.id, az: it) }
    loc
  }
  let(:gcp_vpc) { GcpVpc.create(project_id: project.id, location_id: location.id, name: "ubicloud-#{project.ubid}-#{location.ubid}") }
  let(:ps) {
    ps = PrivateSubnet.create(name: "ps", project_id: project.id, location_id: location.id,
      net4: "10.0.0.0/26", net6: "fd10:9b0b:6b4b:8fbb::/64", state: "waiting")
    Strand.create_with_id(ps, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
    ps
  }
  let(:pls) {
    pls = PrivateLinkService.create(name: "test-psc", project_id: project.id, location_id: location.id, private_subnet_id: ps.id)
    PrivateLinkServicePort.import([:private_link_service_id, :port, :target_port], [[pls.id, 5432, 5432], [pls.id, 6432, 6432]])
    PrivateLinkServiceGcpResource.create_with_id(pls, gcp_vpc_id: gcp_vpc.id, **PrivateLinkServiceGcpResource.initial_names(pls.ubid))
    pls
  }
  let(:st) { Strand.create_with_id(pls, prog: "Vnet::Gcp::PrivateLinkServiceNexus", label: "start") }

  let(:gcp_project) { "test-gcp-project" }
  let(:region) { "us-central1" }
  let(:zone_a) { "us-central1-a" }
  let(:zone_b) { "us-central1-b" }
  let(:region_path) { "projects/test-gcp-project/regions/us-central1" }
  let(:network_url) { "projects/test-gcp-project/global/networks/#{gcp_vpc.name}" }
  let(:subnet_url) { "#{region_path}/subnetworks/ubicloud-#{ps.ubid}" }
  let(:prefix) { "psc-#{pls.ubid[-20..]}" }
  let(:sa_name) { "psc-#{pls.ubid}" }
  let(:endpoint) { "projects/consumer-prj/regions/us-central1/forwardingRules/1234567890" }
  let(:compute_url) { PrivateLinkServiceGcpResource::COMPUTE_URL_PREFIX }

  let(:subnetworks_client) { instance_double(v1::Subnetworks::Rest::Client) }
  let(:region_ops_client) { instance_double(v1::RegionOperations::Rest::Client) }
  let(:zone_ops_client) { instance_double(v1::ZoneOperations::Rest::Client) }
  let(:nfp_client) { instance_double(v1::NetworkFirewallPolicies::Rest::Client) }
  let(:health_checks_client) { instance_double(v1::RegionHealthChecks::Rest::Client) }
  let(:negs_client) { instance_double(v1::NetworkEndpointGroups::Rest::Client) }
  let(:backend_services_client) { instance_double(v1::RegionBackendServices::Rest::Client) }
  let(:forwarding_rules_client) { instance_double(v1::ForwardingRules::Rest::Client) }
  let(:service_attachments_client) { instance_double(v1::ServiceAttachments::Rest::Client) }
  let(:crm_client) { instance_double(Google::Apis::CloudresourcemanagerV3::CloudResourceManagerService) }

  let(:started_op) { v1::Operation.new(name: "op-1", status: :RUNNING) }
  let(:done_op) { v1::Operation.new(name: "op-1", status: :DONE) }
  let(:failed_op) { v1::Operation.new(name: "op-1", status: :DONE, error: v1::Error.new(errors: [v1::Errors.new(code: "QUOTA_EXCEEDED", message: "quota exceeded")])) }
  let(:not_found) { Google::Cloud::NotFoundError.new("not found") }

  before do
    allow(v1::Subnetworks::Rest::Client).to receive(:new).and_return(subnetworks_client)
    allow(v1::RegionOperations::Rest::Client).to receive(:new).and_return(region_ops_client)
    allow(v1::ZoneOperations::Rest::Client).to receive(:new).and_return(zone_ops_client)
    allow(v1::NetworkFirewallPolicies::Rest::Client).to receive(:new).and_return(nfp_client)
    allow(v1::RegionHealthChecks::Rest::Client).to receive(:new).and_return(health_checks_client)
    allow(v1::NetworkEndpointGroups::Rest::Client).to receive(:new).and_return(negs_client)
    allow(v1::RegionBackendServices::Rest::Client).to receive(:new).and_return(backend_services_client)
    allow(v1::ForwardingRules::Rest::Client).to receive(:new).and_return(forwarding_rules_client)
    allow(v1::ServiceAttachments::Rest::Client).to receive(:new).and_return(service_attachments_client)
    allow(Google::Apis::CloudresourcemanagerV3::CloudResourceManagerService).to receive(:new).and_return(crm_client)
    allow(crm_client).to receive_messages("authorization=": nil, client_options: Google::Apis::ClientOptions.new)
    allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds)
      .and_return(instance_double(Google::Auth::ServiceAccountCredentials))
  end

  def gcp
    PrivateLinkServiceGcpResource[pls.id]
  end

  def nat_subnet(cidr, created: true)
    resource = gcp
    PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: resource.id, gcp_vpc_id: resource.gcp_vpc_id,
      cidr:, created:, name: PrivateLinkServiceGcpNatSubnet.name_for(resource, cidr))
  end

  def neg_name(zone)
    "#{prefix}-neg-#{zone}"
  end

  def pending_op(key, scope: "region", scope_value: region)
    refresh_frame(nx, new_values: {key => {"name" => "op-1", "scope" => scope, "scope_value" => scope_value}})
  end

  def expect_region_poll(op)
    expect(region_ops_client).to receive(:get).with(project: gcp_project, region:, operation: "op-1").and_return(op)
  end

  def expect_zone_poll(zone, op)
    expect(zone_ops_client).to receive(:get).with(project: gcp_project, zone:, operation: "op-1").and_return(op)
  end

  def region_op_frame
    {"name" => "op-1", "scope" => "region", "scope_value" => region}
  end

  def zone_op_frame(zone)
    {"name" => "op-1", "scope" => "zone", "scope_value" => zone}
  end

  def expect_op_failure(operation)
    expect(Clog).to receive(:emit).with("private link service GCP operation failed",
      {private_link_service_gcp_op_failed: {ubid: pls.ubid, operation:, error: "quota exceeded (code: QUOTA_EXCEEDED)"}}).and_call_original
  end

  # Returns the primary's VM, placed in zone b.
  def attach_postgres_primary
    allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id, location_id: location.id, name: "pg-gcp",
      target_vm_size: "c4a-standard-lssd-4", target_storage_size_gib: 375,
    ).subject
    pg.update(private_subnet_id: ps.id)
    pls.update(postgres_resource_id: pg.id)
    vm = pg.representative_server.vm
    VmGcpResource.create_with_id(vm, location_az_id: LocationAz.first(location_id: location.id, az: "b").id)
    vm
  end

  # The Sshable the prog reaches through the service's servers.
  def prog_sshable(vm)
    nx.private_link_service.postgres_resource.servers.map(&:vm).find { it.id == vm.id }.sshable
  end

  # Another server of the primary's resource. Create them all before asking
  # for one with prog_server, which is where the prog's own copy is read.
  def create_standby(vm)
    primary = PostgresServer.first(vm_id: vm.id)
    standby_vm = create_vm(project_id: project.id, location_id: location.id, name: "standby-#{SecureRandom.hex(3)}")
    Sshable.create_with_id(standby_vm)
    standby = PostgresServer.create(timeline_id: primary.timeline_id, resource_id: primary.resource_id, vm_id: standby_vm.id,
      is_representative: false, synchronization_status: "ready", timeline_access: "fetch", version: primary.version)
    Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait")
    standby
  end

  # The server as the prog sees it, said to need replacing or not.
  def prog_server(standby, needs_recycling:)
    server = nx.private_link_service.postgres_resource.servers.find { it.id == standby.id }
    allow(server).to receive(:needs_recycling?).and_return(needs_recycling)
    server
  end

  def neg_member(vm_name, ip)
    v1::NetworkEndpointWithHealthStatus.new(
      network_endpoint: v1::NetworkEndpoint.new(instance: "#{compute_url}projects/test-gcp-project/zones/us-central1-b/instances/#{vm_name}", ip_address: ip),
    )
  end

  def connected_endpoint(path = endpoint, psc_connection_id: 42, status: "PENDING", nat_ips: [])
    v1::ServiceAttachmentConnectedEndpoint.new(
      endpoint: "#{compute_url}#{path.sub(%r{/forwardingRules/.*}, "/forwardingRules/consumer-ep")}",
      endpoint_with_id: compute_url + path,
      psc_connection_id:,
      status:,
      consumer_network: "#{compute_url}projects/consumer-prj/global/networks/consumer-net",
      nat_ips:,
    )
  end

  def attachment(accept: [], connected: [], nat_subnets: gcp.nat_subnets.select(&:created).map(&:name), preference: "ACCEPT_MANUAL", reject: [], domain_names: [])
    v1::ServiceAttachment.new(
      name: sa_name,
      fingerprint: "fp-1",
      connection_preference: preference,
      consumer_accept_lists: accept.map { v1::ServiceAttachmentConsumerProjectLimit.new(endpoint_url: compute_url + it) },
      consumer_reject_lists: reject,
      connected_endpoints: connected,
      nat_subnets: nat_subnets.map { "#{compute_url}#{region_path}/subnetworks/#{it}" },
      domain_names:,
    )
  end

  def expect_members(zone, members)
    expect(negs_client).to receive(:list_network_endpoints)
      .with(project: gcp_project, zone:, network_endpoint_group: neg_name(zone)).and_return(members)
  end

  def expect_attachment_get(result)
    expectation = expect(service_attachments_client).to receive(:get).with(project: gcp_project, region:, service_attachment: sa_name)
    result.is_a?(Exception) ? expectation.and_raise(result) : expectation.and_return(result)
  end

  def approve_endpoint(value = endpoint, psc_connection_id: nil)
    PrivateLinkServiceGcpAllowedEndpoint.create(private_link_service_gcp_resource_id: pls.id, position: 0, kind: "endpoint", value:, psc_connection_id:)
  end

  it "classifies every label: the ones from wait up to destroy as background, destroy and after as teardown" do
    labels = described_class.labels.map(&:to_s)
    expect(labels.drop_while { it != "wait" }.take_while { it != "destroy" }).to match_array(described_class::BACKGROUND_LABELS)
    expect(labels.drop_while { it != "destroy" }).to eq described_class::DESTROY_LABELS
  end

  describe "#start" do
    it "naps until the private subnet is ready" do
      ps.strand.update(label: "start")
      expect { nx.start }.to nap(10)
    end

    it "registers a deadline and starts the chain once the subnet waits" do
      expect { nx.start }.to hop("ensure_psc_subnet")
      expect(frame_value(nx, "deadline_target")).to eq("wait")
    end
  end

  describe "#ensure_psc_subnet" do
    let(:nat_name) { "#{prefix}-nat-100-64-0-0-25" }

    def expect_insert(name: nat_name, cidr: "100.64.0.0/25")
      expect(subnetworks_client).to receive(:insert).with(
        project: gcp_project,
        region:,
        subnetwork_resource: v1::Subnetwork.new(
          name:,
          description: "PSC NAT subnet of #{pls.ubid}",
          ip_cidr_range: cidr,
          network: network_url,
          purpose: "PRIVATE_SERVICE_CONNECT",
          stack_type: "IPV4_ONLY",
        ),
      )
    end

    it "moves on once every NAT subnet is created" do
      nat_subnet("100.64.0.0/25")
      expect { nx.ensure_psc_subnet }.to hop("ensure_firewall_rules")
    end

    it "allocates a range for a service that has no NAT subnet" do
      expect { nx.ensure_psc_subnet }.to hop("allocate_psc_subnet")
    end

    it "creates a subnet that is pending" do
      nat_subnet("100.64.0.0/25", created: false)
      expect_insert.and_return(started_op)

      expect { nx.ensure_psc_subnet }.to hop("wait_psc_subnet")
      expect(frame_value(nx, "psc_subnet")).to eq(region_op_frame)
      expect(gcp.nat_subnets.first.created).to be false
    end

    it "takes a subnet that already exists as created" do
      nat_subnet("100.64.0.0/25", created: false)
      expect_insert.and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect(Clog).to receive(:emit).with("private link service PSC NAT subnet created",
        {private_link_service_nat_subnet: {ubid: pls.ubid, cidr: "100.64.0.0/25"}}).and_call_original

      expect { nx.ensure_psc_subnet }.to hop("ensure_firewall_rules")
      expect(gcp.nat_subnets.first.created).to be true
    end

    it "raises when GCP refuses the request itself" do
      nat_subnet("100.64.0.0/25", created: false)
      expect_insert.and_raise(Google::Cloud::InvalidArgumentError.new("Invalid value for field"))

      expect { nx.ensure_psc_subnet }.to raise_error(Google::Cloud::InvalidArgumentError, "Invalid value for field")
      expect(gcp.nat_subnets.map(&:created)).to eq([false])
    end
  end

  describe "#allocate_psc_subnet" do
    it "records the first free range of the pool for ensure_psc_subnet to create" do
      expect(subnetworks_client).to receive(:list).with(project: gcp_project, region:).and_return([
        v1::Subnetwork.new(network: "#{compute_url}#{network_url}", ip_cidr_range: "100.64.0.0/25"),
        v1::Subnetwork.new(network: "#{compute_url}#{network_url}", ip_cidr_range: ""),
        v1::Subnetwork.new(network: "#{compute_url}projects/test-gcp-project/global/networks/other", ip_cidr_range: "100.64.0.128/25"),
      ])

      expect { nx.allocate_psc_subnet }.to hop("ensure_psc_subnet")
      expect(gcp.nat_subnets.map { [it.cidr.to_s, it.name, it.created] }).to eq([["100.64.0.128/25", "#{prefix}-nat-100-64-0-128-25", false]])
    end

    it "skips the ranges GCP refused before and those of other services in the VPC" do
      other = PrivateLinkService.create(name: "other-psc", project_id: project.id, location_id: location.id, private_subnet_id: ps.id)
      other_gcp = PrivateLinkServiceGcpResource.create_with_id(other, gcp_vpc_id: gcp_vpc.id, **PrivateLinkServiceGcpResource.initial_names(other.ubid))
      PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: other_gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.64.0.0/25", name: "other-nat")
      refresh_frame(nx, new_values: {"psc_cidr_conflicts" => ["100.64.0.128/25"]})
      expect(subnetworks_client).to receive(:list).with(project: gcp_project, region:).and_return([])

      expect { nx.allocate_psc_subnet }.to hop("ensure_psc_subnet")
      expect(gcp.nat_subnets.map { it.cidr.to_s }).to eq(["100.64.1.0/25"])
    end

    it "does not allocate inside the Postgres management range" do
      expect(Config).to receive(:gcp_postgres_mgmt_net4).and_return("100.64.0.0/24")
      expect(subnetworks_client).to receive(:list).with(project: gcp_project, region:).and_return([])

      expect { nx.allocate_psc_subnet }.to hop("ensure_psc_subnet")
      expect(gcp.nat_subnets.map { it.cidr.to_s }).to eq(["100.64.1.0/25"])
    end

    it "fails when the pool has no free range" do
      expect(subnetworks_client).to receive(:list).with(project: gcp_project, region:).and_return([
        v1::Subnetwork.new(network: "#{compute_url}#{network_url}", ip_cidr_range: "100.64.0.0/16"),
      ])

      expect { nx.allocate_psc_subnet }.to raise_error(RuntimeError, "No free PSC NAT subnet in 100.64.0.0/19 for #{pls.ubid}")
      expect(gcp.nat_subnets).to be_empty
    end
  end

  describe "#ensure_firewall_rules" do
    let(:tag_value) { Google::Apis::CloudresourcemanagerV3::TagValue.new(name: "tagValues/123456") }

    def expect_tag_lookup
      expect(crm_client).to receive(:get_tag_value_namespaced)
        .with(name: "test-gcp-project/ubicloud-subnet-#{ps.ubid}/active").and_return(tag_value)
    end

    def expect_rule_added(priority:, src_ip_ranges:, ports:, description:)
      expect(nfp_client).to receive(:get_rule).with(project: gcp_project, firewall_policy: gcp_vpc.name, priority:).and_raise(not_found)
      expect(nfp_client).to receive(:add_rule).with(
        project: gcp_project,
        firewall_policy: gcp_vpc.name,
        firewall_policy_rule_resource: v1::FirewallPolicyRule.new(
          priority:,
          direction: "INGRESS",
          action: "allow",
          match: v1::FirewallPolicyRuleMatcher.new(
            src_ip_ranges:,
            dest_ip_ranges: ["10.0.0.0/26"],
            layer4_configs: [v1::FirewallPolicyRuleMatcherLayer4Config.new(ip_protocol: "tcp", ports:)],
          ),
          target_secure_tags: [v1::FirewallPolicyRuleSecureTag.new(name: "tagValues/123456")],
          description:,
        ),
      )
    end

    it "records the first free priority pair of the VPC before it adds the rules" do
      other = PrivateLinkService.create(name: "other-psc", project_id: project.id, location_id: location.id, private_subnet_id: ps.id)
      PrivateLinkServiceGcpResource.create_with_id(other, gcp_vpc_id: gcp_vpc.id, firewall_priority: 9000, **PrivateLinkServiceGcpResource.initial_names(other.ubid))

      expect { nx.ensure_firewall_rules }.to hop("ensure_firewall_rules")
      expect(gcp.firewall_priority).to eq(9002)
    end

    it "adds both rules at its priority pair, the consumer rule for the NAT subnets that are created" do
      gcp.update(firewall_priority: 9002)
      nat_subnet("100.64.0.0/25")
      nat_subnet("100.64.0.128/25", created: false)
      expect_tag_lookup
      expect_rule_added(priority: 9002, src_ip_ranges: ["35.191.0.0/16", "130.211.0.0/22"], ports: ["5432"],
        description: "To allow PSC traffic: load balancer health checks for #{pls.ubid}")
      expect_rule_added(priority: 9003, src_ip_ranges: ["100.64.0.0/25"], ports: ["5432", "6432"],
        description: "To allow PSC traffic: consumer connections for #{pls.ubid}")

      expect { nx.ensure_firewall_rules }.to hop("ensure_health_check")
      expect(gcp.firewall_priority).to eq(9002)
    end

    it "keeps its priority and opens only the ports the project allows, and the PostgreSQL port to the health checks" do
      gcp.update(firewall_priority: 9010)
      project.set_ff_private_link_service_gcp_allowed_ports([6432])
      nat_subnet("100.64.0.0/25")
      expect(Clog).to receive(:emit).with("private link service ports not allowed",
        {private_link_service_ports_refused: {ubid: pls.ubid, refused: ["5432"], exposed: ["6432"]}}).and_call_original
      expect_tag_lookup
      expect_rule_added(priority: 9010, src_ip_ranges: ["35.191.0.0/16", "130.211.0.0/22"], ports: ["5432"],
        description: "To allow PSC traffic: load balancer health checks for #{pls.ubid}")
      expect_rule_added(priority: 9011, src_ip_ranges: ["100.64.0.0/25"], ports: ["6432"],
        description: "To allow PSC traffic: consumer connections for #{pls.ubid}")

      expect { nx.ensure_firewall_rules }.to hop("ensure_health_check")
      expect(gcp.firewall_priority).to eq(9010)
    end

    it "removes the rules and waits when the project allows none of the ports" do
      gcp.update(firewall_priority: 9010)
      project.set_ff_private_link_service_gcp_allowed_ports([])
      expect(Clog).to receive(:emit).with("private link service ports not allowed",
        {private_link_service_ports_refused: {ubid: pls.ubid, refused: ["5432", "6432"], exposed: []}}).and_call_original
      expect(nfp_client).to receive(:remove_rule).with(project: gcp_project, firewall_policy: gcp_vpc.name, priority: 9010)
      expect(nfp_client).to receive(:remove_rule).with(project: gcp_project, firewall_policy: gcp_vpc.name, priority: 9011).and_raise(not_found)

      expect { nx.ensure_firewall_rules }.to nap(5 * 60)
    end
  end

  describe "#ensure_health_check" do
    let(:request) { {project: gcp_project, region:, health_check: "#{prefix}-hc"} }
    let(:resource) {
      v1::HealthCheck.new(
        name: "#{prefix}-hc",
        type: "TCP",
        tcp_health_check: v1::TCPHealthCheck.new(port: 5432),
        check_interval_sec: 5,
        timeout_sec: 5,
        healthy_threshold: 2,
        unhealthy_threshold: 2,
      )
    }

    it "creates the check on the PostgreSQL port" do
      expect(health_checks_client).to receive(:get).with(**request).and_raise(not_found)
      expect(health_checks_client).to receive(:insert).with(project: gcp_project, region:, health_check_resource: resource).and_return(started_op)

      expect { nx.ensure_health_check }.to hop("wait_health_check")
      expect(frame_value(nx, "health_check")).to eq(region_op_frame)
    end

    it "moves on when the check probes the PostgreSQL port" do
      expect(health_checks_client).to receive(:get).with(**request).and_return(resource)

      expect { nx.ensure_health_check }.to hop("ensure_negs")
    end

    it "updates a check that probes another port" do
      existing = v1::HealthCheck.new(name: "#{prefix}-hc", type: "TCP", tcp_health_check: v1::TCPHealthCheck.new(port: 6432))
      expect(health_checks_client).to receive(:get).with(**request).and_return(existing)
      expect(health_checks_client).to receive(:update).with(**request, health_check_resource: resource).and_return(started_op)

      expect { nx.ensure_health_check }.to hop("wait_health_check")
      expect(frame_value(nx, "health_check")).to eq(region_op_frame)
    end

    it "updates a check that is not a TCP check" do
      existing = v1::HealthCheck.new(name: "#{prefix}-hc", type: "HTTP")
      expect(health_checks_client).to receive(:get).with(**request).and_return(existing)
      expect(health_checks_client).to receive(:update).with(**request, health_check_resource: resource).and_return(started_op)

      expect { nx.ensure_health_check }.to hop("wait_health_check")
    end
  end

  describe "#ensure_negs" do
    it "creates the NEG of the first zone that has none" do
      expect(negs_client).to receive(:get).with(project: gcp_project, zone: zone_a, network_endpoint_group: neg_name(zone_a)).and_return(v1::NetworkEndpointGroup.new)
      expect(negs_client).to receive(:get).with(project: gcp_project, zone: zone_b, network_endpoint_group: neg_name(zone_b)).and_raise(not_found)
      expect(negs_client).to receive(:insert).with(
        project: gcp_project,
        zone: zone_b,
        network_endpoint_group_resource: v1::NetworkEndpointGroup.new(
          name: neg_name(zone_b),
          network_endpoint_type: "GCE_VM_IP",
          network: network_url,
          subnetwork: subnet_url,
        ),
      ).and_return(started_op)

      expect { nx.ensure_negs }.to hop("wait_neg")
      expect(frame_value(nx, "neg")).to eq(zone_op_frame(zone_b))
    end

    it "moves on when every zone has its NEG" do
      expect(negs_client).to receive(:get).with(project: gcp_project, zone: zone_a, network_endpoint_group: neg_name(zone_a)).and_return(v1::NetworkEndpointGroup.new)
      expect(negs_client).to receive(:get).with(project: gcp_project, zone: zone_b, network_endpoint_group: neg_name(zone_b)).and_return(v1::NetworkEndpointGroup.new)

      expect { nx.ensure_negs }.to hop("ensure_backend_service")
    end
  end

  describe "#ensure_backend_service" do
    let(:request) { {project: gcp_project, region:, backend_service: "#{prefix}-bs"} }

    it "creates the backend service over the NEGs of every zone" do
      expect(backend_services_client).to receive(:get).with(**request).and_raise(not_found)
      expect(backend_services_client).to receive(:insert).with(
        project: gcp_project,
        region:,
        backend_service_resource: v1::BackendService.new(
          name: "#{prefix}-bs",
          protocol: "TCP",
          load_balancing_scheme: "INTERNAL",
          network: network_url,
          health_checks: ["#{region_path}/healthChecks/#{prefix}-hc"],
          connection_draining: v1::ConnectionDraining.new(draining_timeout_sec: 0),
          backends: [zone_a, zone_b].map {
            v1::Backend.new(group: "projects/test-gcp-project/zones/#{it}/networkEndpointGroups/#{neg_name(it)}", balancing_mode: "CONNECTION")
          },
        ),
      ).and_return(started_op)

      expect { nx.ensure_backend_service }.to hop("wait_backend_service")
      expect(frame_value(nx, "backend_service")).to eq(region_op_frame)
    end

    it "moves on when the backend service exists" do
      expect(backend_services_client).to receive(:get).with(**request).and_return(v1::BackendService.new)

      expect { nx.ensure_backend_service }.to hop("ensure_forwarding_rule")
    end
  end

  describe "#ensure_forwarding_rule" do
    let(:request) { {project: gcp_project, region:, forwarding_rule: "#{prefix}-fr"} }

    it "creates the forwarding rule for all ports" do
      expect(forwarding_rules_client).to receive(:get).with(**request).and_raise(not_found)
      expect(forwarding_rules_client).to receive(:insert).with(
        project: gcp_project,
        region:,
        forwarding_rule_resource: v1::ForwardingRule.new(
          name: "#{prefix}-fr",
          load_balancing_scheme: "INTERNAL",
          I_p_protocol: "TCP",
          all_ports: true,
          ip_version: "IPV4",
          network: network_url,
          subnetwork: subnet_url,
          backend_service: "#{region_path}/backendServices/#{prefix}-bs",
        ),
      ).and_return(started_op)

      expect { nx.ensure_forwarding_rule }.to hop("wait_forwarding_rule")
      expect(frame_value(nx, "forwarding_rule")).to eq(region_op_frame)
      expect(gcp.forwarding_rule_ip).to be_nil
    end

    it "stores the address of the rule once it exists" do
      expect(forwarding_rules_client).to receive(:get).with(**request).and_return(v1::ForwardingRule.new(I_p_address: "10.0.0.9"))

      expect { nx.ensure_forwarding_rule }.to hop("ensure_guest_routes")
      expect(gcp.forwarding_rule_ip.to_s).to eq("10.0.0.9")
    end
  end

  describe "#ensure_guest_routes" do
    let(:route_script) {
      <<~SH
        set -e
        sudo ip route replace local 10.0.0.9/32 dev user-nic table local
        sudo install -m 600 /dev/null /etc/netplan/62-ubicloud-psc.yaml
        sudo tee /etc/netplan/62-ubicloud-psc.yaml >/dev/null
        sudo netplan generate || sudo rm -f /etc/netplan/62-ubicloud-psc.yaml
      SH
    }
    let(:netplan) {
      <<~YAML
        network:
          version: 2
          vlans:
            user-nic:
              routes:
              - to: 10.0.0.9/32
                type: local
                table: 255
      YAML
    }

    before { gcp.update(forwarding_rule_ip: "10.0.0.9") }

    it "moves on without servers" do
      expect { nx.ensure_guest_routes }.to hop("ensure_targets")
    end

    it "adds the route on the servers" do
      vm = attach_postgres_primary
      expect(prog_sshable(vm)).to receive(:_cmd).with(route_script, stdin: netplan, timeout: 30).and_return("")

      expect { nx.ensure_guest_routes }.to hop("ensure_targets")
    end

    it "adds the route on a standby too" do
      vm = attach_postgres_primary
      standby = prog_server(create_standby(vm), needs_recycling: false)
      expect(prog_sshable(vm)).to receive(:_cmd).with(route_script, stdin: netplan, timeout: 30).and_return("")
      expect(standby.vm.sshable).to receive(:_cmd).with(route_script, stdin: netplan, timeout: 30).and_return("")

      expect { nx.ensure_guest_routes }.to hop("ensure_targets")
    end

    it "leaves out a standby that is being replaced or destroyed, but never the primary" do
      vm = attach_postgres_primary
      PostgresServer.first(vm_id: vm.id).incr_recycle
      standbys = [create_standby(vm), create_standby(vm)]
      standbys.last.incr_destroy
      replaced = prog_server(standbys.first, needs_recycling: true)
      destroyed = prog_server(standbys.last, needs_recycling: false)
      expect(prog_sshable(vm)).to receive(:_cmd).with(route_script, stdin: netplan, timeout: 30).and_return("")
      expect(replaced.vm.sshable).not_to receive(:_cmd)
      expect(destroyed.vm.sshable).not_to receive(:_cmd)

      expect { nx.ensure_guest_routes }.to hop("ensure_targets")
    end

    it "waits while the primary cannot be reached" do
      vm = attach_postgres_primary
      expect(prog_sshable(vm)).to receive(:_cmd).with(route_script, stdin: netplan, timeout: 30).and_raise(Errno::ECONNREFUSED)
      expect(Clog).to receive(:emit).with("private link service could not add the guest route",
        {private_link_service_route_failed: {ubid: pls.ubid, vm: vm.ubid, error: "Connection refused"}}).and_call_original
      expect(Clog).to receive(:emit).with("private link service waiting to add the route on the primary", have_attributes(id: pls.id)).and_call_original

      expect { nx.ensure_guest_routes }.to nap(15)
    end
  end

  describe "#ensure_targets" do
    it "waits without a primary" do
      expect(Clog).to receive(:emit).with("private link service waiting for the primary", have_attributes(id: pls.id)).and_call_original

      expect { nx.ensure_targets }.to nap(10)
    end

    it "waits for the primary to be placed in a zone" do
      vm = attach_postgres_primary
      VmGcpResource[vm.id].destroy
      expect(Clog).to receive(:emit).with("private link service waiting for the primary", have_attributes(id: pls.id)).and_call_original

      expect { nx.ensure_targets }.to nap(10)
    end

    context "with a primary" do
      let(:vm) { attach_postgres_primary }
      let(:ip) { vm.private_ipv4.to_s }

      it "attaches the primary to the NEG of its zone" do
        expect_members(zone_b, [neg_member("old-standby", "10.0.0.8")])
        expect(negs_client).to receive(:attach_network_endpoints).with(
          project: gcp_project,
          zone: zone_b,
          network_endpoint_group: neg_name(zone_b),
          network_endpoint_groups_attach_endpoints_request_resource: v1::NetworkEndpointGroupsAttachEndpointsRequest.new(
            network_endpoints: [v1::NetworkEndpoint.new(instance: vm.name, ip_address: ip)],
          ),
        ).and_return(started_op)

        expect { nx.ensure_targets }.to hop("wait_target_attached")
        expect(frame_value(nx, "attach_target")).to eq(zone_op_frame(zone_b))
      end

      it "moves on to the stale endpoints when the primary is attached" do
        expect_members(zone_b, [neg_member("old-standby", "10.0.0.8"), neg_member(vm.name, ip)])

        expect { nx.ensure_targets }.to hop("remove_stale_targets")
      end
    end
  end

  describe "#remove_stale_targets" do
    let(:vm) { attach_postgres_primary }
    let(:ip) { vm.private_ipv4.to_s }

    it "goes back to attach the primary when there is none" do
      expect_members(zone_a, [])
      expect_members(zone_b, [])

      expect { nx.remove_stale_targets }.to hop("ensure_targets")
    end

    it "goes back to attach a primary that is not in the NEG of its zone" do
      vm
      expect_members(zone_a, [neg_member("old-primary", "10.0.0.7")])
      expect_members(zone_b, [])

      expect { nx.remove_stale_targets }.to hop("ensure_targets")
    end

    it "detaches every other endpoint of the primary's zone" do
      expect_members(zone_a, [])
      expect_members(zone_b, [neg_member("old-primary", "10.0.0.7"), neg_member(vm.name, ip), neg_member("old-standby", "10.0.0.8")])
      expect(negs_client).to receive(:detach_network_endpoints).with(
        project: gcp_project,
        zone: zone_b,
        network_endpoint_group: neg_name(zone_b),
        network_endpoint_groups_detach_endpoints_request_resource: v1::NetworkEndpointGroupsDetachEndpointsRequest.new(
          network_endpoints: [
            v1::NetworkEndpoint.new(instance: "old-primary", ip_address: "10.0.0.7"),
            v1::NetworkEndpoint.new(instance: "old-standby", ip_address: "10.0.0.8"),
          ],
        ),
      ).and_return(started_op)

      expect { nx.remove_stale_targets }.to hop("wait_stale_targets_removed")
      expect(frame_value(nx, "detach_targets")).to eq(zone_op_frame(zone_b))
    end

    it "detaches the endpoints left in another zone" do
      expect_members(zone_a, [neg_member("old-primary", "10.0.0.7")])
      expect_members(zone_b, [neg_member(vm.name, ip)])
      expect(negs_client).to receive(:detach_network_endpoints).with(
        project: gcp_project,
        zone: zone_a,
        network_endpoint_group: neg_name(zone_a),
        network_endpoint_groups_detach_endpoints_request_resource: v1::NetworkEndpointGroupsDetachEndpointsRequest.new(
          network_endpoints: [v1::NetworkEndpoint.new(instance: "old-primary", ip_address: "10.0.0.7")],
        ),
      ).and_return(started_op)

      expect { nx.remove_stale_targets }.to hop("wait_stale_targets_removed")
      expect(frame_value(nx, "detach_targets")).to eq(zone_op_frame(zone_a))
    end

    it "moves on once the primary is the only endpoint" do
      expect_members(zone_a, [])
      expect_members(zone_b, [neg_member(vm.name, ip)])

      expect { nx.remove_stale_targets }.to hop("ensure_service_attachment")
    end
  end

  describe "#ensure_service_attachment" do
    let(:sa_uri) { "#{region_path}/serviceAttachments/#{sa_name}" }

    def expect_insert(domain_names: [])
      expect(service_attachments_client).to receive(:insert).with(
        project: gcp_project,
        region:,
        service_attachment_resource: v1::ServiceAttachment.new(
          name: sa_name,
          connection_preference: "ACCEPT_MANUAL",
          nat_subnets: ["#{region_path}/subnetworks/#{prefix}-nat-100-64-0-0-25"],
          target_service: "#{region_path}/forwardingRules/#{prefix}-fr",
          enable_proxy_protocol: false,
          reconcile_connections: true,
          domain_names:,
        ),
      )
    end

    before do
      nat_subnet("100.64.0.0/25")
      nat_subnet("100.64.0.128/25", created: false)
    end

    it "creates the attachment closed, over the created NAT subnets" do
      expect_attachment_get(not_found)
      expect_insert.and_return(started_op)

      expect { nx.ensure_service_attachment }.to hop("wait_service_attachment")
      expect(frame_value(nx, "service_attachment")).to eq(region_op_frame)
      expect(gcp.service_attachment_uri).to be_nil
    end

    it "creates the attachment with the DNS domain of a service that has a private DNS name" do
      pls.update(private_dns_name: "*.pgubid.private.c0.example.com")
      expect_attachment_get(not_found)
      expect_insert(domain_names: ["pgubid.private.c0.example.com."]).and_return(started_op)

      expect { nx.ensure_service_attachment }.to hop("wait_service_attachment")
    end

    it "stores the URI of an attachment that exists" do
      expect_attachment_get(attachment)

      expect { nx.ensure_service_attachment }.to hop("ensure_service_attachment_config")
      expect(gcp.service_attachment_uri).to eq(sa_uri)
    end

    it "raises when GCP refuses the create" do
      expect_attachment_get(not_found)
      expect_insert.and_raise(Google::Cloud::InvalidArgumentError.new("bad NAT subnet"))

      expect { nx.ensure_service_attachment }.to raise_error(Google::Cloud::InvalidArgumentError, "bad NAT subnet")
    end
  end

  describe "#ensure_service_attachment_config" do
    let(:nat_url) { "#{region_path}/subnetworks/#{prefix}-nat-100-64-0-0-25" }

    def expect_patch(accept: [], nat_subnets: [nat_url], domain_names: [])
      expect(service_attachments_client).to receive(:patch).with(
        project: gcp_project,
        region:,
        service_attachment: sa_name,
        service_attachment_resource: v1::ServiceAttachment.new(
          fingerprint: "fp-1",
          connection_preference: "ACCEPT_MANUAL",
          reconcile_connections: true,
          consumer_accept_lists: accept.map { v1::ServiceAttachmentConsumerProjectLimit.new(endpoint_url: compute_url + it) },
          nat_subnets: nat_subnets.map { compute_url + it },
          domain_names:,
        ),
      )
    end

    before { nat_subnet("100.64.0.0/25") }

    it "finishes when the attachment accepts what is approved and connected" do
      approve_endpoint
      expect_attachment_get(attachment(accept: [endpoint], connected: [connected_endpoint(status: "ACCEPTED")]))
      expect(Clog).to receive(:emit).with("private link service reconciled", have_attributes(id: pls.id)).and_call_original

      expect { nx.ensure_service_attachment_config }.to hop("wait")
      expect(gcp.allowed_endpoints.map { [it.connected, it.status] }).to eq([[true, "ACCEPTED"]])
    end

    it "patches the accept list to the approved endpoints that are connected" do
      approve_endpoint
      PrivateLinkServiceGcpAllowedEndpoint.create(private_link_service_gcp_resource_id: pls.id, position: 1, kind: "endpoint",
        value: "projects/consumer-prj/regions/us-central1/forwardingRules/999")
      other = "projects/other-prj/regions/us-central1/forwardingRules/777"
      expect_attachment_get(attachment(connected: [connected_endpoint, connected_endpoint(other, psc_connection_id: 43)]))
      expect_patch(accept: [endpoint]).and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
      expect(frame_value(nx, "service_attachment_config")).to eq(region_op_frame)
      expect(gcp.allowed_endpoints.map(&:connected)).to eq([true, false])
    end

    it "patches an accept list that holds what is no longer approved" do
      expect_attachment_get(attachment(accept: [endpoint], connected: [connected_endpoint(status: "ACCEPTED")]))
      expect_patch.and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
    end

    it "patches an attachment that accepts automatically" do
      expect_attachment_get(attachment(preference: "ACCEPT_AUTOMATIC"))
      expect_patch.and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
    end

    it "patches an attachment that rejects consumers" do
      expect_attachment_get(attachment(reject: ["consumer-prj"]))
      expect_patch.and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
    end

    it "patches an attachment that lacks a created NAT subnet" do
      nat_subnet("100.64.0.128/25")
      expect_attachment_get(attachment(nat_subnets: ["#{prefix}-nat-100-64-0-0-25"]))
      expect_patch(nat_subnets: [nat_url, "#{region_path}/subnetworks/#{prefix}-nat-100-64-0-128-25"]).and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
    end

    it "sends the DNS domain back as the attachment has it" do
      domain_names = ["pgubid.private.c0.example.com."]
      expect_attachment_get(attachment(preference: "ACCEPT_AUTOMATIC", domain_names:))
      expect_patch(domain_names:).and_return(started_op)

      expect { nx.ensure_service_attachment_config }.to hop("wait_service_attachment_config")
    end

    it "fails when GCP refuses the patch" do
      expect_attachment_get(attachment(preference: "ACCEPT_AUTOMATIC"))
      expect_patch.and_raise(Google::Cloud::FailedPreconditionError.new("stale fingerprint"))

      expect { nx.ensure_service_attachment_config }.to raise_error(Google::Cloud::FailedPreconditionError, "stale fingerprint")
      expect(frame_value(nx, "service_attachment_config")).to be_nil
    end

    # Emptying the accept list depends on it: without the empty list in the
    # body, GCP would leave the list as it is.
    it "relies on the client sending the empty lists of the message" do
      request = v1::PatchServiceAttachmentRequest.new(project: gcp_project, region:, service_attachment: sa_name,
        service_attachment_resource: v1::ServiceAttachment.new(fingerprint: "fp-1"))
      _, uri, _, body = v1::ServiceAttachments::Rest::ServiceStub.transcode_patch_request(request)

      expect(uri).to eq("/compute/v1/#{region_path}/serviceAttachments/#{sa_name}")
      expect(JSON.parse(body)).to include("fingerprint" => "fp-1", "consumerAcceptLists" => [], "consumerRejectLists" => [])
    end
  end

  describe "#wait_psc_subnet" do
    before do
      nat_subnet("100.64.0.128/25", created: false)
      pending_op("psc_subnet")
    end

    it "naps while the create operation runs" do
      expect_region_poll(started_op)

      expect { nx.wait_psc_subnet }.to nap(5)
      expect(frame_value(nx, "psc_subnet")).to eq(region_op_frame)
      expect(gcp.nat_subnets.first.created).to be false
    end

    it "marks the subnet created once the operation is done" do
      expect_region_poll(done_op)
      expect(Clog).to receive(:emit).with("private link service PSC NAT subnet created",
        {private_link_service_nat_subnet: {ubid: pls.ubid, cidr: "100.64.0.128/25"}}).and_call_original

      expect { nx.wait_psc_subnet }.to hop("ensure_firewall_rules")
      expect(gcp.nat_subnets.first.created).to be true
      expect(frame_value(nx, "psc_subnet")).to be_nil
    end

    it "gives up a range GCP cannot use, adding it to the ones refused before, and tries the next" do
      refresh_frame(nx, new_values: {"psc_cidr_conflicts" => ["100.64.0.0/25"]})
      conflict = "Invalid IPCidrRange: 100.64.0.128/25 conflicts with existing subnetwork 'other' in region 'us-central1'."
      expect_region_poll(v1::Operation.new(name: "op-1", status: :DONE, http_error_status_code: 400, http_error_message: "BAD REQUEST",
        error: v1::Error.new(errors: [v1::Errors.new(code: "INVALID_USAGE", message: conflict)])))
      expect(Clog).to receive(:emit).with("private link service PSC NAT subnet range refused",
        {private_link_service_nat_conflict: {ubid: pls.ubid, cidr: "100.64.0.128/25", error: "BAD REQUEST (HTTP 400); #{conflict} (code: INVALID_USAGE)"}}).and_call_original

      expect { nx.wait_psc_subnet }.to hop("ensure_psc_subnet")
      expect(gcp.nat_subnets).to be_empty
      expect(frame_value(nx, "psc_cidr_conflicts")).to eq(["100.64.0.0/25", "100.64.0.128/25"])
      expect(frame_value(nx, "psc_subnet")).to be_nil
    end

    it "raises on any other failure and keeps the range" do
      name = "#{prefix}-nat-100-64-0-128-25"
      expect_region_poll(failed_op)
      expect { nx.wait_psc_subnet }.to raise_error(RuntimeError, "GCP subnet #{name} creation failed: quota exceeded (code: QUOTA_EXCEEDED)")

      expect_region_poll(v1::Operation.new(name: "op-1", status: :DONE, error: v1::Error.new(errors: [v1::Errors.new(code: "INVALID_USAGE", message: "Invalid purpose")])))
      expect { nx.wait_psc_subnet }.to raise_error(RuntimeError, "GCP subnet #{name} creation failed: Invalid purpose (code: INVALID_USAGE)")

      expect(gcp.nat_subnets.map(&:created)).to eq([false])
      expect(frame_value(nx, "psc_subnet")).to eq(region_op_frame)
      expect(frame_value(nx, "psc_cidr_conflicts")).to be_nil
    end
  end

  # A wait label polls the operation and hops on: forward for a single
  # resource, back to its label where that works through several items.
  # A failed operation is logged and the label that started it runs again.
  [
    ["wait_health_check", "health_check", "ensure_health_check", "ensure_negs"],
    ["wait_neg", "neg", "ensure_negs", "ensure_negs", true],
    ["wait_backend_service", "backend_service", "ensure_backend_service", "ensure_forwarding_rule"],
    ["wait_forwarding_rule", "forwarding_rule", "ensure_forwarding_rule", nil],
    ["wait_target_attached", "attach_target", "ensure_targets", "remove_stale_targets", true],
    ["wait_stale_targets_removed", "detach_targets", "remove_stale_targets", "remove_stale_targets", true],
    ["wait_service_attachment", "service_attachment", "ensure_service_attachment", nil],
    ["wait_service_attachment_config", "service_attachment_config", "ensure_service_attachment_config", nil],
    ["wait_service_attachment_deleted", "delete_service_attachment", "delete_service_attachment", "delete_forwarding_rule"],
    ["wait_forwarding_rule_deleted", "delete_forwarding_rule", "delete_forwarding_rule", "delete_backend_service"],
    ["wait_backend_service_deleted", "delete_backend_service", "delete_backend_service", "delete_negs"],
    ["wait_neg_deleted", "delete_neg", "delete_negs", "delete_negs", true],
    ["wait_health_check_deleted", "delete_health_check", "delete_health_check", "delete_firewall_rules"],
    ["wait_psc_subnet_deleted", "delete_psc_subnet", "delete_psc_subnets", "delete_psc_subnets"],
  ].each do |label, key, started_by, next_label, zonal|
    describe "##{label}" do
      define_method(:expect_poll) do |op|
        zonal ? expect_zone_poll(zone_a, op) : expect_region_poll(op)
      end

      before do
        zonal ? pending_op(key, scope: "zone", scope_value: zone_a) : pending_op(key)
      end

      it "naps while the operation runs" do
        expect_poll(started_op)

        expect { nx.public_send(label) }.to nap(5)
        expect(frame_value(nx, key)).not_to be_nil
      end

      if next_label
        it "hops to #{next_label} once the operation is done" do
          expect_poll(done_op)

          expect { nx.public_send(label) }.to hop(next_label)
          expect(frame_value(nx, key)).to be_nil
        end
      end

      it "logs a failed operation and runs #{started_by} again later" do
        expect_poll(failed_op)
        expect_op_failure(key)

        expect { nx.public_send(label) }.to hop(started_by, nap: 15)
        expect(frame_value(nx, key)).to be_nil
      end
    end
  end

  describe "#wait_forwarding_rule" do
    it "stores the address of the rule once it is created" do
      pending_op("forwarding_rule")
      expect_region_poll(done_op)
      expect(forwarding_rules_client).to receive(:get).with(project: gcp_project, region:, forwarding_rule: "#{prefix}-fr")
        .and_return(v1::ForwardingRule.new(I_p_address: "10.0.0.9"))

      expect { nx.wait_forwarding_rule }.to hop("ensure_guest_routes")
      expect(gcp.forwarding_rule_ip.to_s).to eq("10.0.0.9")
      expect(frame_value(nx, "forwarding_rule")).to be_nil
    end
  end

  describe "#wait_service_attachment" do
    it "stores the URI of the attachment once it is created" do
      pending_op("service_attachment")
      expect_region_poll(done_op)

      expect { nx.wait_service_attachment }.to hop("ensure_service_attachment_config")
      expect(gcp.service_attachment_uri).to eq("#{region_path}/serviceAttachments/#{sa_name}")
      expect(frame_value(nx, "service_attachment")).to be_nil
    end
  end

  describe "#wait_service_attachment_config" do
    it "finishes once the patch is done" do
      pending_op("service_attachment_config")
      expect_region_poll(done_op)
      expect(Clog).to receive(:emit).with("private link service reconciled", have_attributes(id: pls.id)).and_call_original

      expect { nx.wait_service_attachment_config }.to hop("wait")
      expect(frame_value(nx, "service_attachment_config")).to be_nil
    end
  end

  describe "#wait" do
    it "reconciles the whole chain on reconcile" do
      st
      pls.incr_reconcile

      expect { nx.wait }.to hop("ensure_psc_subnet")
      expect(Semaphore.where(strand_id: st.id, name: "reconcile").count).to eq(0)
      expect(frame_value(nx, "deadline_target")).to eq("wait")
    end

    it "applies the accept list on update_permissions" do
      st
      pls.incr_update_permissions

      expect { nx.wait }.to hop("ensure_service_attachment_config")
      expect(Semaphore.where(strand_id: st.id, name: "update_permissions").count).to eq(0)
      expect(frame_value(nx, "deadline_target")).to eq("wait")
    end

    it "checks the connections at once on reconcile_connections" do
      st
      pls.incr_reconcile_connections

      expect { nx.wait }.to hop("reconcile_connections")
      expect(Semaphore.where(strand_id: st.id, name: "reconcile_connections").count).to eq(0)
    end

    it "checks the connections otherwise" do
      expect { nx.wait }.to hop("reconcile_connections")
      expect(frame_value(nx, "deadline_target")).to be_nil
    end
  end

  describe "#reconcile_connections" do
    def expect_route_check(vm)
      expect(prog_sshable(vm)).to receive(:_cmd).with("ip -4 -o route show table local 10.0.0.9/32 dev user-nic", timeout: 15)
    end

    # What GCP reports for a NAT subnet: its own count of free addresses.
    def expect_nat_utilization(free, cidr: "100.64.0.0/25")
      name = "#{prefix}-nat-#{cidr.tr("./", "-")}"
      expect(subnetworks_client).to receive(:get).with(project: gcp_project, region:, subnetwork: name, views: "WITH_UTILIZATION").and_return(
        v1::Subnetwork.new(name:, ip_cidr_range: cidr, utilization_details: v1::SubnetworkUtilizationDetails.new(
          ipv4_utilizations: [v1::SubnetworkUtilizationDetailsIPV4Utilization.new(total_free_ip: free, total_allocated_ip: 128 - free)],
        )),
      )
    end

    before do
      nat_subnet("100.64.0.0/25")
      gcp.update(forwarding_rule_ip: "10.0.0.9")
    end

    it "leaves the connections alone without an attachment and checks again later" do
      expect_attachment_get(not_found)

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
    end

    it "applies the accept list when an approved endpoint connected, leaving the rows to that label" do
      approve_endpoint(nil, psc_connection_id: "42")
      expect_attachment_get(attachment(connected: [connected_endpoint]))

      expect { nx.reconcile_connections }.to hop("ensure_service_attachment_config")
      expect(gcp.allowed_endpoints.map { [it.value, it.connected, it.status] }).to eq([[nil, false, nil]])
    end

    it "saves what the connections say and checks again later when the attachment accepts what is approved and connected" do
      approve_endpoint
      expect_attachment_get(attachment(accept: [endpoint], connected: [connected_endpoint(status: "ACCEPTED")]))
      expect_nat_utilization(123)

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
      expect(gcp.allowed_endpoints.map { [it.connected, it.status] }).to eq([[true, "ACCEPTED"]])
      expect(gcp.nat_subnets.count).to eq(1)
    end

    it "grows the NAT range when 2 or fewer addresses are free in its subnets" do
      nat_subnet("100.64.0.128/25")
      expect_attachment_get(attachment)
      expect_nat_utilization(0)
      expect_nat_utilization(2, cidr: "100.64.0.128/25")
      expect(Clog).to receive(:emit).with("private link service growing its PSC NAT range",
        {private_link_service_nat_growth: {ubid: pls.ubid, free: 2}}).and_call_original

      expect { nx.reconcile_connections }.to hop("allocate_psc_subnet")
    end

    it "does not grow the NAT range while more addresses than that are free" do
      expect_attachment_get(attachment)
      expect_nat_utilization(3)

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
      expect(gcp.nat_subnets.count).to eq(1)
    end

    it "adds the guest route again on a server that lost it" do
      vm = attach_postgres_primary
      expect_attachment_get(attachment)
      expect_nat_utilization(123)
      expect_route_check(vm).and_return("\n")

      expect { nx.reconcile_connections }.to hop("ensure_guest_routes")
    end

    it "does not check the guest route of a standby that is being replaced" do
      vm = attach_postgres_primary
      replaced = prog_server(create_standby(vm), needs_recycling: true)
      expect_attachment_get(attachment)
      expect_nat_utilization(123)
      expect_route_check(vm).and_return("local 10.0.0.9 dev user-nic scope host\n")
      expect(replaced.vm.sshable).not_to receive(:_cmd)

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
    end

    it "checks again later when every server has the guest route" do
      vm = attach_postgres_primary
      expect_attachment_get(attachment)
      expect_nat_utilization(123)
      expect_route_check(vm).and_return("local 10.0.0.9 dev user-nic scope host\n")

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
    end

    it "takes the guest route of an unreachable server as present" do
      vm = attach_postgres_primary
      expect_attachment_get(attachment)
      expect_nat_utilization(123)
      expect_route_check(vm).and_raise(Sshable::SshTimeout.new("ip", "", "", nil, nil))

      expect { nx.reconcile_connections }.to hop("wait", nap: 5 * 60)
    end
  end

  describe "#destroy" do
    it "registers a deadline and starts the teardown" do
      st
      pls.incr_destroy

      expect { nx.destroy }.to hop("delete_service_attachment")
      expect(Semaphore.where(strand_id: st.id, name: "destroy").count).to eq(0)
      expect(frame_value(nx, "deadline_target")).to be_nil
      expect(frame_value(nx, "deadline_at")).not_to be_nil
    end
  end

  [
    ["delete_service_attachment", :service_attachments_client, :service_attachment, "delete_forwarding_rule"],
    ["delete_forwarding_rule", :forwarding_rules_client, :forwarding_rule, "delete_backend_service"],
    ["delete_backend_service", :backend_services_client, :backend_service, "delete_negs"],
    ["delete_health_check", :health_checks_client, :health_check, "delete_firewall_rules"],
  ].each do |label, client_name, key, next_label|
    describe "##{label}" do
      let(:client) { public_send(client_name) }
      let(:request) {
        names = {service_attachment: sa_name, forwarding_rule: "#{prefix}-fr", backend_service: "#{prefix}-bs", health_check: "#{prefix}-hc"}
        {project: gcp_project, region:}.merge(key => names.fetch(key))
      }

      it "starts the delete" do
        expect(client).to receive(:delete).with(**request).and_return(started_op)

        expect { nx.public_send(label) }.to hop("wait_#{key}_deleted")
        expect(frame_value(nx, label)).to eq(region_op_frame)
      end

      it "moves on when it is gone" do
        expect(client).to receive(:delete).with(**request).and_raise(not_found)

        expect { nx.public_send(label) }.to hop(next_label)
      end
    end
  end

  describe "#delete_service_attachment" do
    it "deletes the attachment named in the stored URI" do
      gcp.update(service_attachment_uri: "#{region_path}/serviceAttachments/psc-earlier-name")
      expect(service_attachments_client).to receive(:delete).with(project: gcp_project, region:, service_attachment: "psc-earlier-name").and_return(started_op)

      expect { nx.delete_service_attachment }.to hop("wait_service_attachment_deleted")
    end
  end

  describe "#delete_negs" do
    it "deletes the NEG of the first zone that still has one" do
      expect(negs_client).to receive(:delete).with(project: gcp_project, zone: zone_a, network_endpoint_group: neg_name(zone_a)).and_raise(not_found)
      expect(negs_client).to receive(:delete).with(project: gcp_project, zone: zone_b, network_endpoint_group: neg_name(zone_b)).and_return(started_op)

      expect { nx.delete_negs }.to hop("wait_neg_deleted")
      expect(frame_value(nx, "delete_neg")).to eq(zone_op_frame(zone_b))
    end

    it "deletes one NEG at a time" do
      expect(negs_client).to receive(:delete).with(project: gcp_project, zone: zone_a, network_endpoint_group: neg_name(zone_a)).and_return(started_op)

      expect { nx.delete_negs }.to hop("wait_neg_deleted")
      expect(frame_value(nx, "delete_neg")).to eq(zone_op_frame(zone_a))
    end

    it "moves on when every NEG is gone" do
      expect(negs_client).to receive(:delete).with(project: gcp_project, zone: zone_a, network_endpoint_group: neg_name(zone_a)).and_raise(not_found)
      expect(negs_client).to receive(:delete).with(project: gcp_project, zone: zone_b, network_endpoint_group: neg_name(zone_b)).and_raise(not_found)

      expect { nx.delete_negs }.to hop("remove_guest_routes")
    end
  end

  describe "#remove_guest_routes" do
    let(:script) {
      <<~SH
        sudo ip route del local 10.0.0.9/32 dev user-nic table local || true
        sudo rm -f /etc/netplan/62-ubicloud-psc.yaml
        sudo netplan generate || true
      SH
    }

    it "moves on when the forwarding rule never got an address" do
      attach_postgres_primary

      expect { nx.remove_guest_routes }.to hop("delete_health_check")
    end

    it "moves on when the PostgreSQL resource is gone" do
      gcp.update(forwarding_rule_ip: "10.0.0.9")

      expect { nx.remove_guest_routes }.to hop("delete_health_check")
    end

    it "removes the route from every server" do
      vm = attach_postgres_primary
      gcp.update(forwarding_rule_ip: "10.0.0.9")
      expect(prog_sshable(vm)).to receive(:_cmd).with(script, timeout: 30).and_return("")

      expect { nx.remove_guest_routes }.to hop("delete_health_check")
    end

    it "moves on when a server cannot be reached" do
      vm = attach_postgres_primary
      gcp.update(forwarding_rule_ip: "10.0.0.9")
      expect(prog_sshable(vm)).to receive(:_cmd).with(script, timeout: 30).and_raise(Sshable::SshError.new("ip", "", "boom", 1, nil))
      expect(Clog).to receive(:emit).with("private link service could not remove the guest route",
        {private_link_service_route_failed: {ubid: pls.ubid, vm: vm.ubid, error: "command exited with an error: ip"}}).and_call_original

      expect { nx.remove_guest_routes }.to hop("delete_health_check")
    end
  end

  describe "#delete_firewall_rules" do
    it "moves on when no priority was taken" do
      expect { nx.delete_firewall_rules }.to hop("delete_psc_subnets")
    end

    it "removes both rules" do
      gcp.update(firewall_priority: 9010)
      expect(nfp_client).to receive(:remove_rule).with(project: gcp_project, firewall_policy: gcp_vpc.name, priority: 9010)
      expect(nfp_client).to receive(:remove_rule).with(project: gcp_project, firewall_policy: gcp_vpc.name, priority: 9011).and_raise(not_found)

      expect { nx.delete_firewall_rules }.to hop("delete_psc_subnets")
    end
  end

  describe "#delete_psc_subnets" do
    def expect_delete(name)
      expect(subnetworks_client).to receive(:delete).with(project: gcp_project, region:, subnetwork: name)
    end

    it "skips the subnets that are gone and deletes the next one" do
      nat_subnet("100.64.0.0/25")
      nat_subnet("100.64.0.128/25")
      nat_subnet("100.64.1.0/25", created: false)
      expect_delete("#{prefix}-nat-100-64-0-0-25").and_raise(not_found)
      expect_delete("#{prefix}-nat-100-64-0-128-25").and_return(started_op)

      expect { nx.delete_psc_subnets }.to hop("wait_psc_subnet_deleted")
      expect(frame_value(nx, "delete_psc_subnet")).to eq(region_op_frame)
    end

    it "destroys the service once every subnet is gone" do
      nat_subnet("100.64.0.0/25")
      approve_endpoint
      expect_delete("#{prefix}-nat-100-64-0-0-25").and_raise(not_found)
      expect(Clog).to receive(:emit).with("private link service destroyed", have_attributes(id: pls.id)).and_call_original

      expect { nx.delete_psc_subnets }.to exit({"msg" => "private link service destroyed"})
      expect(PrivateLinkService[pls.id]).to be_nil
      expect(PrivateLinkServiceGcpResource[pls.id]).to be_nil
      expect(PrivateLinkServiceGcpNatSubnet.where(gcp_vpc_id: gcp_vpc.id).count).to eq(0)
      expect(PrivateLinkServiceGcpAllowedEndpoint.where(private_link_service_gcp_resource_id: pls.id).count).to eq(0)
      expect(PrivateLinkServicePort.where(private_link_service_id: pls.id).count).to eq(0)
    end

    it "destroys a service that has no subnets" do
      expect(Clog).to receive(:emit).with("private link service destroyed", have_attributes(id: pls.id)).and_call_original

      expect { nx.delete_psc_subnets }.to exit({"msg" => "private link service destroyed"})
      expect(PrivateLinkService[pls.id]).to be_nil
    end
  end
end

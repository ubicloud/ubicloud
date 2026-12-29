# frozen_string_literal: true

require "aws-sdk-ec2"
require_relative "../../spec_helper"

RSpec.describe Clover, "private-link-service" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }

  let(:aws_location) { create_private_location(project:) }
  let(:ps) { Prog::Vnet::SubnetNexus.assemble(project.id, name: "ps-aws", location_id: aws_location.id).subject }
  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id, location_id: aws_location.id, name: "pg-aws",
      target_vm_size: "standard-2", target_storage_size_gib: 128, target_version: "16",
    ).subject
  end
  let(:ec2) { Aws::EC2::Client.new(stub_responses: true) }

  def assemble_pls(name, subnet = ps, **)
    Prog::Vnet::PrivateLinkServiceNexus.assemble(
      project_id: project.id, private_subnet_id: subnet.id, name:, allowed_principals: ["arn:aws:iam::123456789012:root"],
      postgres_resource_id: nil, ports: [[5432, 5432], [6432, 6432]], ip_address_type: "ipv4", aws_supported_regions: [], aws_allowed_vpc_endpoints: [], **,
    ).subject
  end

  def base
    "/project/#{project.ubid}/location/#{aws_location.display_name}/private-link-service"
  end

  def pg_base
    "/project/#{project.ubid}/location/#{aws_location.display_name}/postgres/#{pg.name}/private-link-service"
  end

  def body
    JSON.parse(last_response.body)
  end

  # A replacement policy needs an entry for the account and for its personal access token.
  def grant(action, object_id: nil)
    [user.id, @pat.id].each do |subject_id|
      AccessControlEntry.create(project_id: project.id, subject_id:, action_id: ActionType::NAME_MAP[action], object_id:)
    end
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      project.set_ff_private_link_service_aws(true)
      allow(Config).to receive_messages(private_link_service_enabled: true, postgres_service_project_id: Project.create(name: "postgres-service").id)
      pls = assemble_pls("pl-1")
      [
        [:get, "/project/#{project.ubid}/private-link-service"],
        [:get, base],
        [:post, "#{base}/pl-2", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["*"]}}],
        [:get, "#{base}/#{pls.name}"],
        [:patch, "#{base}/#{pls.name}", {aws: {allowed_vpc_endpoints: []}}],
        [:delete, "#{base}/#{pls.name}"],
        [:get, pg_base],
        [:post, pg_base, {name: "pl-3", aws: {allowed_principals: ["*"]}}],
      ].each do |method, path, params|
        send(method, path, params&.to_json)
        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    # login_api before anything references project: the token is issued with the project.
    before do
      login_api
      project.set_ff_private_link_service_aws(true)
      allow(Config).to receive_messages(private_link_service_enabled: true, postgres_service_project_id: Project.create(name: "postgres-service").id)
    end

    describe "feature flag" do
      it "returns 404 everywhere while the installation has private link services disabled, whatever the project flag says" do
        pls = assemble_pls("pl-1")
        allow(Config).to receive(:private_link_service_enabled).and_return(false)

        get "/project/#{project.ubid}/private-link-service"
        expect(last_response.status).to eq 404
        get base
        expect(last_response.status).to eq 404
        post "#{base}/pl-2", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response.status).to eq 404
        get "#{base}/#{pls.name}"
        expect(last_response.status).to eq 404
        get pg_base
        expect(last_response).to have_api_error(404, "private link services are not enabled for this project")
      end

      it "returns 404 everywhere while the provider is not enabled for the project" do
        pls = assemble_pls("pl-1")
        project.set_ff_private_link_service_aws(false)

        get "/project/#{project.ubid}/private-link-service"
        expect(last_response.status).to eq 404
        get base
        expect(last_response.status).to eq 404
        get "#{base}/#{pls.name}"
        expect(last_response.status).to eq 404
        get pg_base
        expect(last_response).to have_api_error(404, "private link services are not enabled for this project")
      end
    end

    describe "list" do
      it "lists the project's services, and only the location's under the location" do
        assemble_pls("pl-1")
        assemble_pls("pl-2")

        get "/project/#{project.ubid}/private-link-service"
        expect(last_response.status).to eq 200
        expect(body["items"].map { it["name"] }.sort).to eq ["pl-1", "pl-2"]
        expect(body["count"]).to eq 2

        get base
        expect(last_response.status).to eq 200
        expect(body["items"].map { it["name"] }.sort).to eq ["pl-1", "pl-2"]
        expect(body["items"].first.keys).not_to include("aws")

        get "/project/#{project.ubid}/location/#{Location[Location::HETZNER_FSN1_ID].display_name}/private-link-service"
        expect(last_response.status).to eq 404
      end

      it "lists only the services the user may view" do
        pls_one = assemble_pls("pl-1")
        assemble_pls("pl-2")
        AccessControlEntry.dataset.destroy
        grant("PrivateLinkService:view", object_id: pls_one.id)

        get base
        expect(last_response.status).to eq 200
        expect(body["items"].map { it["name"] }).to eq ["pl-1"]
      end
    end

    describe "create by name" do
      it "creates a service in the subnet with the PostgreSQL defaults and shows it" do
        post "#{base}/pl-1", {private_subnet_id: ps.ubid, aws: {allowed_principals: [" arn:aws:iam::222222222222:root ", "arn:aws:iam::222222222222:root"]}}.to_json

        expect(last_response.status).to eq 200
        pls = PrivateLinkService.first(name: "pl-1")
        expect(pls.private_subnet_id).to eq ps.id
        expect(pls.strand.label).to eq "start"
        expect(body["id"]).to eq pls.ubid
        expect(body["state"]).to eq "creating"
        expect(body["private_subnet"]).to eq "ps-aws"
        expect(body["postgres_resource"]).to be_nil
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::222222222222:root"]
        expect(body["ports"]).to eq [{"port" => 5432, "target_port" => 5432}, {"port" => 6432, "target_port" => 6432}]
        expect(body["private_dns_name"]).to be_nil
        expect(body["private_hostname"]).to be_nil
        expect(body["aws"]).to eq({"service_name" => nil, "service_id" => nil, "supported_regions" => [], "allowed_vpc_endpoints" => [], "registered_target_ips" => [], "private_dns_verification_state" => nil})
        expect(DB[:audit_log].where(ubid_type: "pn", action: "create").count).to eq 1
      end

      it "attaches a PostgreSQL resource from the subnet and takes custom ports and approved endpoints" do
        post "#{base}/pl-pg", {private_subnet_id: pg.private_subnet.ubid, postgres_resource_id: pg.ubid, ports: [15432], target_ports: [5432], ip_address_type: "dual", aws: {allowed_principals: ["*"], allowed_vpc_endpoints: [{vpc_endpoint_id: " vpce-0123456789abcdef1 ", description: " analytics team "}, {vpc_endpoint_id: "vpce-0123456789abcdef0"}]}}.to_json

        expect(last_response.status).to eq 200
        expect(body["postgres_resource"]).to eq pg.ubid
        expect(body["ports"]).to eq [{"port" => 15432, "target_port" => 5432}]
        expect(body["ip_address_type"]).to eq "dual"
        expect(body["aws"]["allowed_vpc_endpoints"]).to eq [{"vpc_endpoint_id" => "vpce-0123456789abcdef0", "description" => ""}, {"vpc_endpoint_id" => "vpce-0123456789abcdef1", "description" => "analytics team"}]
        expect(body["private_dns_name"]).to be_nil
        expect(body["private_hostname"]).to eq pg.private_hostname

        post "#{base}/pl-zero", {private_subnet_id: pg.private_subnet.ubid, ports: [0], target_ports: [5432], aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: ports")
        post "#{base}/pl-zero", {private_subnet_id: pg.private_subnet.ubid, ports: [5432], target_ports: [-1], aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: ports")
        expect(PrivateLinkService.where(name: "pl-zero").count).to eq 0

        post "#{base}/pl-bad", {private_subnet_id: pg.private_subnet.ubid, aws: {allowed_principals: ["*"], allowed_vpc_endpoints: [{vpc_endpoint_id: "vpce-xyz"}, {vpc_endpoint_id: "i-0123456789abcdef0", description: "x"}]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: allowed_vpc_endpoints")
        expect(JSON.parse(last_response.body).dig("error", "details", "allowed_vpc_endpoints")).to end_with("invalid: vpce-xyz, i-0123456789abcdef0")
      end

      it "rejects a subnet outside the location, a resource outside the subnet, a taken name and a bad region" do
        other = Prog::Vnet::SubnetNexus.assemble(project.id, name: "ps-hetzner", location_id: Location::HETZNER_FSN1_ID).subject
        post "#{base}/pl-1", {private_subnet_id: other.ubid, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id")

        post "#{base}/pl-1", {private_subnet_id: ps.ubid, postgres_resource_id: pg.ubid, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: postgres_resource_id")

        assemble_pls("taken")
        post "#{base}/taken", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: name")

        post "#{base}/pl-1", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["arn:aws:iam::123456789012:group/admins"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: allowed_principals")
        expect(JSON.parse(last_response.body).dig("error", "details", "allowed_principals")).to end_with("invalid: arn:aws:iam::123456789012:group/admins")

        post "#{base}/pl-1", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["*"], supported_regions: ["mars-1"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: supported_regions")
        expect(PrivateLinkService.count).to eq 1
      end

      it "requires PrivateLinkService:create" do
        AccessControlEntry.dataset.destroy
        grant("PrivateSubnet:edit")

        post "#{base}/pl-1", {private_subnet_id: ps.ubid, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response.status).to eq 403
      end
    end

    describe "show" do
      it "shows a service by name or id with its provider state, and 404s otherwise" do
        pls = assemble_pls("pl-1")
        aws = pls.private_link_service_aws_resource
        aws.update(service_name: "com.amazonaws.vpce.us-west-2.vpce-svc-0123", service_id: "vpce-svc-0123", registered_target_ips: Sequel.pg_array(["10.0.0.5"], :inet), supported_regions: Sequel.pg_array(["eu-west-1"], :text))
        PrivateLinkServiceAwsAllowedEndpoint.create(private_link_service_aws_resource_id: aws.id, vpc_endpoint_id: "vpce-a", description: "analytics team")

        get "#{base}/pl-1"
        expect(last_response.status).to eq 200
        expect(body["id"]).to eq pls.ubid
        expect(body["location"]).to eq aws_location.display_name
        expect(body["aws"]).to eq({
          "service_name" => "com.amazonaws.vpce.us-west-2.vpce-svc-0123", "service_id" => "vpce-svc-0123",
          "supported_regions" => ["eu-west-1"], "allowed_vpc_endpoints" => [{"vpc_endpoint_id" => "vpce-a", "description" => "analytics team"}],
          "registered_target_ips" => ["10.0.0.5"], "private_dns_verification_state" => nil,
        })

        get "#{base}/#{pls.ubid}"
        expect(last_response.status).to eq 200
        expect(body["name"]).to eq "pl-1"

        get "#{base}/nope"
        expect(last_response.status).to eq 404
      end
    end

    describe "update" do
      let(:pls) do
        pls = assemble_pls("pl-1")
        pls.strand.update(label: "wait")
        pls
      end

      before do
        allow(Aws::EC2::Client).to receive(:new).and_return(ec2)
        ec2.stub_responses(:describe_regions, regions: %w[us-west-2 eu-west-1].map { {region_name: it} })
      end

      it "changes the settings that are given and leaves the others alone" do
        patch "#{base}/#{pls.name}", {aws: {allowed_principals: ["arn:aws:iam::333333333333:role/app"]}}.to_json
        expect(last_response.status).to eq 200
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::333333333333:role/app"]
        expect(pls.reload.update_permissions_set?).to be true
        expect(pls.reconcile_set?).to be false
        expect(pls.reconcile_connections_set?).to be false

        patch "#{base}/#{pls.name}", {aws: {supported_regions: ["eu-west-1"]}}.to_json
        expect(last_response.status).to eq 200
        expect(body["aws"]["supported_regions"]).to eq ["eu-west-1"]
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::333333333333:role/app"]
        expect(pls.reload.reconcile_set?).to be true

        patch "#{base}/#{pls.name}", {aws: {supported_regions: []}}.to_json
        expect(last_response.status).to eq 200
        expect(body["aws"]["supported_regions"]).to eq []

        patch "#{base}/#{pls.name}", {aws: {allowed_principals: ["not-an-arn"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: allowed_principals")
        expect(pls.reload.allowed_principals).to eq ["arn:aws:iam::333333333333:role/app"]

        patch "#{base}/#{pls.name}", {aws: {allowed_vpc_endpoints: [{vpc_endpoint_id: "vpce-0123456789abcdef0", description: "analytics team"}]}}.to_json
        expect(last_response.status).to eq 200
        expect(body["aws"]["allowed_vpc_endpoints"]).to eq [{"vpc_endpoint_id" => "vpce-0123456789abcdef0", "description" => "analytics team"}]
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::333333333333:role/app"]
        expect(pls.reload.reconcile_connections_set?).to be true

        patch "#{base}/#{pls.name}", {aws: {allowed_vpc_endpoints: [{vpc_endpoint_id: "nope"}]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: allowed_vpc_endpoints")
        expect(pls.reload.private_link_service_aws_resource.allowed_endpoints.map(&:vpc_endpoint_id)).to eq ["vpce-0123456789abcdef0"]
        expect(DB[:audit_log].where(ubid_type: "pn", action: "update").count).to eq 4
      end

      it "changes nothing when the body carries no setting" do
        patch "#{base}/#{pls.name}", {}.to_json
        expect(last_response.status).to eq 200
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::123456789012:root"]
        expect(pls.reload.update_permissions_set?).to be false
        expect(pls.reconcile_set?).to be false
        expect(pls.reconcile_connections_set?).to be false
      end

      it "rejects a region the account has not enabled" do
        patch "#{base}/#{pls.name}", {aws: {supported_regions: ["ap-south-1"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: supported_regions")
        expect(body.dig("error", "details", "supported_regions")).to eq "Not enabled in the provider's AWS account: ap-south-1"
      end

      it "reports a failed check against the provider account as a field error" do
        ec2.stub_responses(:describe_regions, "AuthFailure")
        patch "#{base}/#{pls.name}", {aws: {supported_regions: ["eu-west-1"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: supported_regions")
        expect(body.dig("error", "details", "supported_regions")).to eq "Could not check the regions enabled in the provider's AWS account, try again"
        expect(pls.reload.reconcile_set?).to be false
      end

      it "rejects a blank principal as a bad request" do
        patch "#{base}/#{pls.name}", {aws: {allowed_principals: [""]}}.to_json
        expect(last_response.status).to eq 400
        expect(body.dig("error", "type")).to eq "InvalidRequest"
        expect(pls.reload.allowed_principals).to eq ["arn:aws:iam::123456789012:root"]
      end

      it "refuses GCP settings on an AWS service" do
        patch "#{base}/#{pls.name}", {gcp: {approved_projects: [{project: "consumer-project"}]}, aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: gcp", {"gcp" => "Only a private link service in a GCP location has GCP settings"})
        expect(pls.reload.allowed_principals).to eq ["arn:aws:iam::123456789012:root"]
        expect(Semaphore.where(strand_id: pls.id).count).to eq 0
        expect(DB[:audit_log].where(ubid_type: "pn").count).to eq 0
      end

      it "requires PrivateLinkService:edit" do
        AccessControlEntry.dataset.destroy
        grant("PrivateLinkService:view")

        patch "#{base}/#{pls.name}", {aws: {allowed_vpc_endpoints: []}}.to_json
        expect(last_response.status).to eq 403
      end
    end

    describe "delete" do
      it "schedules the service for deletion" do
        pls = assemble_pls("pl-1")
        pls.strand.update(label: "wait")

        delete "#{base}/#{pls.name}"
        expect(last_response.status).to eq 204
        expect(pls.reload.destroy_set?).to be true
        expect(DB[:audit_log].where(ubid_type: "pn", action: "destroy").count).to eq 1
      end

      it "requires PrivateLinkService:delete" do
        pls = assemble_pls("pl-1")
        AccessControlEntry.dataset.destroy
        grant("PrivateLinkService:edit")

        delete "#{base}/#{pls.name}"
        expect(last_response.status).to eq 403
        expect(pls.reload.destroy_set?).to be false
      end
    end

    describe "GCP" do
      let(:gcp_location) {
        Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
          display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
      }
      let(:gcp_vpc) { GcpVpc.create(project_id: project.id, location_id: gcp_location.id, name: "ubicloud-vpc-test") }
      let(:pls) {
        ps = create_gcp_private_subnet(gcp_vpc, "ps-gcp", 0)
        pls = PrivateLinkService.create(project_id: project.id, location_id: gcp_location.id, private_subnet_id: ps.id, name: "psc-1")
        Strand.create_with_id(pls, prog: "Vnet::Gcp::PrivateLinkServiceNexus", label: "wait")
        PrivateLinkServiceGcpResource.create_with_id(pls, gcp_vpc_id: gcp_vpc.id, **PrivateLinkServiceGcpResource.initial_names(pls.ubid))
        pls
      }
      let(:gcp_base) { "/project/#{project.ubid}/location/#{gcp_location.display_name}/private-link-service" }
      let(:url) { "#{gcp_base}/#{pls.name}" }
      let(:endpoint) { "projects/consumer-project/regions/us-central1/forwardingRules/1673827880183912117" }
      let(:gcp_pg) { create_gcp_postgres_resource(gcp_vpc, "pg-gcp", 1) }
      let(:gcp_pg_base) { "/project/#{project.ubid}/location/#{gcp_location.display_name}/postgres/#{gcp_pg.name}/private-link-service" }
      let(:new_gcp_section) {
        {
          "service_attachment_uri" => nil, "forwarding_rule_ip" => nil, "nat_cidrs" => [], "private_dns_state" => nil, "private_dns_error" => nil,
          "accept_list" => [], "approved_endpoints" => [], "approved_psc_connections" => [], "approved_projects" => [], "approved_networks" => [],
        }
      }

      def approve(position, kind: "endpoint", **)
        PrivateLinkServiceGcpAllowedEndpoint.create(private_link_service_gcp_resource_id: pls.id, position:, kind:, **)
      end

      before do
        project.set_ff_private_link_service_gcp(true)
      end

      describe "create by name" do
        it "creates a closed service for a dual-NIC PostgreSQL resource, without a private DNS name" do
          post "#{gcp_base}/psc-new", {private_subnet_id: gcp_pg.private_subnet.ubid, postgres_resource_id: gcp_pg.ubid, ip_address_type: "ipv4"}.to_json

          expect(last_response.status).to eq 200
          created = PrivateLinkService.first(name: "psc-new")
          expect(created.location_id).to eq gcp_location.id
          expect(created.private_subnet_id).to eq gcp_pg.private_subnet_id
          expect(created.private_link_service_aws_resource).to be_nil
          expect(created.private_link_service_gcp_resource.gcp_vpc_id).to eq gcp_vpc.id
          expect(created.strand.prog).to eq "Vnet::Gcp::PrivateLinkServiceNexus"
          expect(created.strand.label).to eq "start"
          expect(body).to include(
            "id" => created.ubid, "name" => "psc-new", "state" => "creating", "location" => "gcp-us-central1", "private_subnet" => "pg-gcp-subnet",
            "postgres_resource" => gcp_pg.ubid, "allowed_principals" => [], "ip_address_type" => "dual", "private_dns_name" => nil,
            "ports" => [{"port" => 5432, "target_port" => 5432}, {"port" => 6432, "target_port" => 6432}],
          )
          expect(body).not_to have_key("aws")
          expect(body["gcp"]).to eq new_gcp_section
          expect(DB[:audit_log].where(ubid_type: "pn", action: "create").count).to eq 1
        end

        it "derives the private DNS name from a database whose zone is served" do
          allow(Config).to receive(:postgres_service_project_id).and_return(project.id)
          zone = DnsZone.create(project_id: project.id, name: gcp_pg.hostname_suffix)
          server = DnsServer.create(name: "ns.#{gcp_pg.hostname_suffix}")
          zone.add_dns_server(server)
          server.add_vm(create_vm(project_id: project.id, name: "dns-vm"))

          post "#{gcp_base}/psc-new", {private_subnet_id: gcp_pg.private_subnet.ubid, postgres_resource_id: gcp_pg.ubid}.to_json
          expect(last_response.status).to eq 200
          private_dns_name = "*.#{gcp_pg.ubid}.private.#{gcp_pg.hostname_suffix}"
          expect(body["private_dns_name"]).to eq private_dns_name
          expect(body["gcp"]).to eq new_gcp_section.merge("private_dns_state" => "pending")
          expect(PrivateLinkService.first(name: "psc-new").private_dns_name).to eq private_dns_name
        end

        it "rejects a missing or single-NIC resource, ports GCP cannot serve and a subnet outside the location" do
          subnet = gcp_pg.private_subnet.ubid
          post "#{gcp_base}/psc-new", {private_subnet_id: subnet}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: postgres_resource_id", {"postgres_resource_id" => "A GCP service needs a PostgreSQL resource"})

          single = create_gcp_postgres_resource(gcp_vpc, "pg-single", 2, dual_nic: false)
          post "#{gcp_base}/psc-new", {private_subnet_id: single.private_subnet.ubid, postgres_resource_id: single.ubid}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: postgres_resource_id", {"postgres_resource_id" => "The PostgreSQL resource must use dual-NIC servers"})

          post "#{gcp_base}/psc-new", {private_subnet_id: subnet, postgres_resource_id: gcp_pg.ubid, ports: [15432], target_ports: [5432]}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: ports", {"ports" => "GCP does not remap ports: port and target port must be equal"})

          post "#{gcp_base}/psc-new", {private_subnet_id: subnet, postgres_resource_id: gcp_pg.ubid, ports: [5432, 22]}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: ports", {"ports" => "Port 22 cannot be exposed; this project may expose: 5432, 6432"})

          post "#{gcp_base}/psc-new", {private_subnet_id: ps.ubid, postgres_resource_id: gcp_pg.ubid}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id", {"private_subnet_id" => "Private subnet not found in a GCP location"})

          post "#{gcp_base}/#{pls.name}", {private_subnet_id: subnet, postgres_resource_id: gcp_pg.ubid}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "A private link service named 'psc-1' already exists in location 'gcp-us-central1'"})

          expect(PrivateLinkService.select_map(:name)).to eq ["psc-1"]
          expect(DB[:audit_log].where(ubid_type: "pn").count).to eq 0
        end

        it "requires PrivateLinkService:create" do
          subnet = gcp_pg.private_subnet.ubid
          AccessControlEntry.dataset.destroy
          grant("PrivateSubnet:view")
          grant("Postgres:edit")

          post "#{gcp_base}/psc-new", {private_subnet_id: subnet, postgres_resource_id: gcp_pg.ubid}.to_json
          expect(last_response.status).to eq 403
          expect(PrivateLinkService.count).to eq 0
        end
      end

      describe "under a PostgreSQL resource" do
        it "creates the resource's service in its subnet and shows it" do
          post gcp_pg_base, {name: "psc-pg"}.to_json

          expect(last_response.status).to eq 200
          expect(body).to include("name" => "psc-pg", "postgres_resource" => gcp_pg.ubid, "private_subnet" => "pg-gcp-subnet", "ip_address_type" => "dual", "private_dns_name" => nil)
          expect(body["gcp"]).to eq new_gcp_section
          created = PrivateLinkService.first(name: "psc-pg")
          expect(created.postgres_resource_id).to eq gcp_pg.id
          expect(created.strand.prog).to eq "Vnet::Gcp::PrivateLinkServiceNexus"
          expect(DB[:audit_log].where(ubid_type: "pn", action: "create").count).to eq 1

          get gcp_pg_base
          expect(last_response.status).to eq 200
          expect(body["id"]).to eq created.ubid
          expect(body["gcp"]).to eq new_gcp_section

          post gcp_pg_base, {name: "psc-second"}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: postgres_resource_id", {"postgres_resource_id" => "PostgreSQL resource already has a private link service"})
        end

        it "returns 404 while the project does not have the GCP provider enabled" do
          gcp_pg
          project.set_ff_private_link_service_gcp(false)

          get gcp_pg_base
          expect(last_response).to have_api_error(404, "private link services are not enabled for this project")
          post gcp_pg_base, {name: "psc-pg"}.to_json
          expect(last_response).to have_api_error(404, "private link services are not enabled for this project")
          expect(PrivateLinkService.count).to eq 0
        end
      end

      describe "show and list" do
        it "shows the service attachment, NAT ranges and every approved list, with the private DNS fields null" do
          gcp = pls.private_link_service_gcp_resource
          PrivateLinkServiceGcpNatSubnet.create(private_link_service_gcp_resource_id: gcp.id, gcp_vpc_id: gcp_vpc.id, cidr: "100.16.0.0/23", name: "psc-nat-0", created: true)
          approve(0, value: endpoint, connected: true, status: "ACCEPTED", description: "analytics team")
          approve(1, psc_connection_id: "999")

          get url
          expect(last_response.status).to eq 200
          expect(body["private_dns_name"]).to be_nil
          expect(body["gcp"]).to eq new_gcp_section.merge(
            "nat_cidrs" => ["100.16.0.0/23"],
            "accept_list" => [{"value" => endpoint, "connection_limit" => nil}],
            "approved_endpoints" => [{"endpoint" => endpoint, "connected" => true, "status" => "ACCEPTED", "description" => "analytics team"}],
            "approved_psc_connections" => [{"psc_connection_id" => "999", "state" => "unmatched", "endpoint" => nil, "connected" => false, "status" => nil, "description" => ""}],
          )

          attachment = "projects/p/regions/us-central1/serviceAttachments/psc-#{pls.ubid}"
          gcp.update(service_attachment_uri: attachment, forwarding_rule_ip: "10.0.0.9")
          get "#{gcp_base}/#{pls.ubid}"
          expect(last_response.status).to eq 200
          expect(body["gcp"]).to include("service_attachment_uri" => attachment, "forwarding_rule_ip" => "10.0.0.9", "private_dns_state" => nil, "private_dns_error" => nil)

          pls.update(private_dns_name: "*.pgubid.private.c0.example.com")
          get url
          expect(body["private_dns_name"]).to eq "*.pgubid.private.c0.example.com"
          expect(body["gcp"]).to include("private_dns_state" => "active", "private_dns_error" => nil)

          gcp.allowed_endpoints_dataset.destroy
          approve(0, kind: "project", value: "consumer-project", connection_limit: 3, connected: true, status: "2 accepted", description: "analytics team")
          get url
          expect(body["gcp"]).to include(
            "accept_list" => [{"value" => "consumer-project", "connection_limit" => 3}], "approved_endpoints" => [], "approved_psc_connections" => [],
            "approved_projects" => [{"project" => "consumer-project", "connection_limit" => 3, "connected" => true, "status" => "2 accepted", "description" => "analytics team"}],
          )

          gcp.allowed_endpoints_dataset.destroy
          network = "projects/consumer-project/global/networks/vpc"
          approve(0, kind: "network", value: network, connection_limit: 10)
          get url
          expect(body["gcp"]).to include(
            "accept_list" => [{"value" => network, "connection_limit" => 10}], "approved_projects" => [],
            "approved_networks" => [{"network" => network, "connection_limit" => 10, "connected" => false, "status" => nil, "description" => ""}],
          )
        end

        it "lists the location's services without their provider section" do
          pls
          assemble_pls("pl-aws")

          get gcp_base
          expect(last_response.status).to eq 200
          expect(body["items"].map { it["name"] }).to eq ["psc-1"]
          expect(body["items"].first).not_to have_key("gcp")

          get "/project/#{project.ubid}/private-link-service"
          expect(last_response.status).to eq 200
          expect(body["items"].map { it["name"] }.sort).to eq ["pl-aws", "psc-1"]

          project.set_ff_private_link_service_gcp(false)
          get gcp_base
          expect(last_response.status).to eq 404
          get url
          expect(last_response.status).to eq 404
        end
      end

      it "refuses AWS settings on a GCP service" do
        [
          {allowed_vpc_endpoints: [{vpc_endpoint_id: "vpce-0123456789abcdef0"}]},
          {allowed_principals: ["*"]},
          {supported_regions: ["us-east-1"]},
        ].each do |aws|
          patch url, {aws:, gcp: {approved_endpoints: [{endpoint:}]}}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: aws", {"aws" => "Only a private link service in an AWS location has AWS settings"})
        end
        expect(pls.reload.allowed_principals).to eq []
        expect(pls.private_link_service_gcp_resource.approved_endpoints).to eq []
        expect(Semaphore.where(strand_id: pls.id).count).to eq 0
        expect(DB[:audit_log].where(ubid_type: "pn").count).to eq 0
      end

      it "requires PrivateLinkService:edit to change the consumer access, and changes nothing for an empty section" do
        patch url, {gcp: {}}.to_json
        expect(last_response.status).to eq 200
        expect(body["gcp"]).to eq new_gcp_section
        expect(Semaphore.where(strand_id: pls.id).count).to eq 0
        expect(DB[:audit_log].where(ubid_type: "pn").count).to eq 0

        AccessControlEntry.dataset.destroy
        grant("PrivateLinkService:view")
        patch url, {gcp: {approved_endpoints: [{endpoint:}]}}.to_json
        expect(last_response.status).to eq 403
        expect(pls.private_link_service_gcp_resource.approved_endpoints).to eq []
      end

      it "takes PSC connection IDs and endpoints together" do
        patch url, {gcp: {approved_endpoints: [{endpoint:, description: "team a"}], approved_psc_connections: [{psc_connection_id: "42"}]}}.to_json
        expect(last_response.status).to eq 200
        expect(body["gcp"]).not_to have_key "consumer_type"
        expect(body["gcp"]["approved_endpoints"]).to eq [{"endpoint" => endpoint, "connected" => false, "status" => nil, "description" => "team a"}]
        expect(body["gcp"]["approved_psc_connections"].map { it["psc_connection_id"] }).to eq ["42"]
      end

      it "rejects mixing endpoints, projects and networks" do
        patch url, {gcp: {approved_endpoints: [{endpoint:}], approved_projects: [{project: "consumer-project"}]}}.to_json
        expect(last_response.status).to eq 400
        expect(body.dig("error", "details", "approved_endpoints")).to include "A service accepts consumers of one kind"

        patch url, {gcp: {approved_endpoints: [{endpoint:}]}}.to_json
        expect(last_response.status).to eq 200

        # Entries of another kind are refused while the endpoint is approved.
        patch url, {gcp: {approved_networks: [{network: "projects/consumer-project/global/networks/vpc"}]}}.to_json
        expect(last_response.status).to eq 400
        expect(body.dig("error", "details", "approved_networks")).to include "This one has PSC endpoints and PSC connection IDs, so VPC networks cannot be added"
        patch url, {gcp: {approved_projects: [{project: "consumer-project"}]}}.to_json
        expect(last_response.status).to eq 400
        expect(pls.private_link_service_gcp_resource.approved_endpoints.size).to eq 1

        # The kind is changed by emptying the old lists in the same request.
        patch url, {gcp: {approved_endpoints: [], approved_projects: [{project: "consumer-project", connection_limit: 2}]}}.to_json
        expect(last_response.status).to eq 200
        expect(body["gcp"]["approved_endpoints"]).to eq []
        expect(body["gcp"]["approved_projects"].map { [it["project"], it["connection_limit"]] }).to eq [["consumer-project", 2]]
      end
    end

    describe "under a PostgreSQL resource" do
      it "shows the service exposing the resource" do
        assemble_pls("pl-pg", pg.private_subnet, postgres_resource_id: pg.id)
        assemble_pls("pl-other", pg.private_subnet)

        get pg_base
        expect(last_response.status).to eq 200
        expect(body["name"]).to eq "pl-pg"
        expect(body["postgres_resource"]).to eq pg.ubid
        expect(body["allowed_principals"]).to eq ["arn:aws:iam::123456789012:root"]
        expect(body["aws"].keys).to include("service_name", "allowed_vpc_endpoints")
      end

      it "returns 404 while the resource has no service" do
        get pg_base
        expect(last_response.status).to eq 404
      end

      it "refuses a second service for the resource" do
        assemble_pls("pl-pg", pg.private_subnet, postgres_resource_id: pg.id)

        post pg_base, {name: "pl-second", aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: postgres_resource_id", {"postgres_resource_id" => "PostgreSQL resource already has a private link service"})
        expect(PrivateLinkService.where(name: "pl-second")).to be_empty
      end

      it "creates a service attached to the resource in its subnet" do
        post pg_base, {name: "pl-pg", aws: {allowed_principals: ["*"]}}.to_json

        expect(last_response.status).to eq 200
        expect(body["name"]).to eq "pl-pg"
        expect(body["postgres_resource"]).to eq pg.ubid
        expect(body["private_subnet"]).to eq pg.private_subnet.name
        expect(body["ports"].map { it["port"] }).to eq [5432, 6432]
        pls = PrivateLinkService.first(name: "pl-pg")
        expect(pls.target_vms.map(&:id)).to eq [pg.representative_server.vm_id]
      end

      it "requires Postgres:edit on the resource and PrivateLinkService:create on the project" do
        AccessControlEntry.dataset.destroy
        grant("Postgres:view")
        grant("PrivateLinkService:create")
        post pg_base, {name: "pl-pg", aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response.status).to eq 403

        grant("Postgres:edit")
        post pg_base, {name: "pl-pg", aws: {allowed_principals: ["*"]}}.to_json
        expect(last_response.status).to eq 200
      end
    end
  end
end

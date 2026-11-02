# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-with-permission",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      target_version: "16",
    ).subject
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      postgres_project = Project.create(name: "default")
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)

      [
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/read-replica"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/promote-read-replica"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/promote"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/foo_ubid"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/restore"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/reset-superuser-password"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/create-client-cert-keypart"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-backup-schedule"],
      ].each do |method, path|
        send method, path

        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
      postgres_project = Project.create(name: "default")
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
    end

    describe "list" do
      it "empty" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"]).to eq([])
      end

      it "success single" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(1)
      end

      it "success multiple" do
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: Location::HETZNER_FSN1_ID,
          name: "pg-test-2",
          target_vm_size: "standard-2",
          target_storage_size_gib: 128,
        )

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(2)
      end
    end

    describe "create" do
      it "with a private subnet IPv4 range" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-range", {
          size: "standard-2",
          storage_size: 64,
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "test-postgres-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "with an invalid private subnet IPv4 range" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-range", {
          size: "standard-2",
          storage_size: 64,
          private_subnet_ipv4_range: "8.8.8.0/24",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_ipv4_range")
        expect(PostgresResource.where(name: "test-postgres-range").count).to eq(0)
      end

      it "success" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-no-ha", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["name"]).to eq("test-postgres-no-ha")
        expect(response).to have_key("created_at")
        expect(response["created_at"]).to match(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[Z+-]/)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-async", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "async",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-async")

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-sync", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-sync")

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
          pg_config: {"wal_level" => "logical"},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")

        get "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")

        get "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config/config"
        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"wal_level" => "logical"})
      end

      it "creates the database at target_version, in both API versions" do
        ["application/json", "application/vnd.ubicloud+json; version=2"].each_with_index do |accept, i|
          header "Accept", accept
          post "/project/#{project.ubid}/location/eu-central-h1/postgres/pg-#{i}", {size: "standard-2", storage_size: 64, target_version: "17"}.to_json

          expect(last_response.status).to eq(200)
          expect(last_response["deprecation"]).to be_nil
          expect(JSON.parse(last_response.body)["target_version"]).to eq("17")
        end
      end

      it "takes the deprecated version as target_version in API version 1, with a warning" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres", {size: "standard-2", storage_size: 64, version: "17"}.to_json

        expect(last_response.status).to eq(200)
        expect(last_response["warning"]).to eq('299 - "version is deprecated: use target_version instead"')
        expect(JSON.parse(last_response.body)["target_version"]).to eq("17")
      end

      it "refuses version together with target_version" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres", {size: "standard-2", storage_size: 64, version: "17", target_version: "16"}.to_json

        expect(last_response).to have_api_error(400, "version and target_version name one value; send only target_version", {"version" => "send only target_version"})
        expect(PostgresResource.count).to eq(0)
      end

      it "refuses version in API version 2" do
        header "Accept", "application/vnd.ubicloud+json; version=2"
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres", {size: "standard-2", storage_size: 64, version: "17"}.to_json

        expect(last_response).to have_api_error(400, "version was removed in API version 2: use target_version instead")
      end

      it "names the colliding columns when the name is taken" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-2",
          storage_size: 64,
        }.to_json

        message = "project_id and location_id and name is already taken"
        expect(last_response).to have_api_error(400, message, {"name" => message})
      end

      it "ignores submitted flavor" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config", {
          size: "standard-2",
          storage_size: 64,
          flavor: "invalid",
        }.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")
        expect(JSON.parse(last_response.body)["flavor"]).to eq("standard")
      end

      it "invalid location" do
        project.set_ff_visible_locations(["latitude-fra"])
        post "/project/#{project.ubid}/location/eu-central-a1/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: location", {"location" => "Invalid location. Available options: eu-central-h1, us-east-1, us-east-a2, us-west-2"})
      end

      it "location not exist" do
        post "/project/#{project.ubid}/location/not-exist-location/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location")
      end

      it "invalid size" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "invalid-size",
          storage_size: 64,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "Invalid size."})
      end

      it "refuses the legacy burstable sizes on create" do
        {"burstable-1" => "hobby-1", "burstable-2" => "hobby-2"}.each do |size, hobby|
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
            size:,
            storage_size: 64,
          }.to_json

          expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "Invalid size. Use #{hobby} instead."})
        end
        expect(PostgresResource.where(name: "test-postgres").count).to eq 0
      end

      it "refuses the legacy burstable sizes on update" do
        {"burstable-1" => "hobby-1", "burstable-2" => "hobby-2"}.each do |size, hobby|
          patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
            size:,
          }.to_json

          expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "Invalid size. Use #{hobby} instead."})
        end
        expect(pg.reload.target_vm_size).to eq "standard-2"
      end

      it "invalid config values" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "valid config values" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          pg_config: {"wal_level" => "logical"},
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "can set and update tags" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
          tags: [{key: "env", value: "test"}, {key: "team", value: "devops"}],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["tags"]).to eq([{"key" => "env", "value" => "test"}, {"key" => "team", "value" => "devops"}])

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          tags: [{key: "env", value: "prod"}, {key: "team", value: "devops"}],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["tags"]).to eq([{"key" => "env", "value" => "prod"}, {"key" => "team", "value" => "devops"}])
      end

      it "fails to create if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-no-ha", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "test-postgres-no-ha"]).to be_nil
      end

      it "fails to update database properties if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(pg.reload.target_vm_size).to eq("standard-2")
      end

      it "fails to create read-replica if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "my-read-replica"]).to be_nil
      end

      it "fails to restore if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: Time.now.utc.to_datetime.rfc3339,
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "restored-pg"]).to be_nil
      end

      it "can update database properties" do
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
          storage_size: 256,
          ha_type: "async",
        }.to_json

        expect(pg.reload.target_vm_size).to eq("standard-8")
        expect(pg.reload.target_storage_size_gib).to eq(256)
        expect(pg.reload.ha_type).to eq("async")
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("size", "storage_size")).to eq("size" => "standard-8", "storage_size" => 256)
      end

      describe "after storage auto-scale raised the targets" do
        before do
          allow(Util).to receive(:send_email)
          expect(pg.representative_server).to receive(:disk_usage_percent).and_return(92)
          pg.handle_storage_auto_scale
          expect(pg.reload.values.slice(:target_vm_size, :target_storage_size_gib)).to eq(target_vm_size: "standard-2", target_storage_size_gib: 256)
        end

        it "leaves them raised when a PATCH resends the requested size" do
          patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
            size: "standard-2",
            storage_size: 128,
            ha_type: "async",
          }.to_json

          expect(last_response.status).to eq(200)
          expect(JSON.parse(last_response.body).slice("size", "storage_size", "target_vm_size", "target_storage_size_gib", "ha_type")).to eq(
            "size" => "standard-2", "storage_size" => 128, "target_vm_size" => "standard-2", "target_storage_size_gib" => 256, "ha_type" => "async",
          )
          expect(pg.reload.storage_auto_scale_action_performed_90_set?).to be true
        end

        it "moves them when a PATCH requests a new size" do
          patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
            size: "standard-4",
            storage_size: 512,
          }.to_json

          expect(last_response.status).to eq(200)
          expect(JSON.parse(last_response.body).slice("size", "storage_size", "target_vm_size", "target_storage_size_gib")).to eq(
            "size" => "standard-4", "storage_size" => 512, "target_vm_size" => "standard-4", "target_storage_size_gib" => 512,
          )
          expect(pg.reload.storage_auto_scale_action_performed_90_set?).to be false
        end

        it "moves only the target whose request changes" do
          patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
            size: "standard-4",
          }.to_json

          expect(last_response.status).to eq(200)
          expect(pg.reload.values.slice(:target_vm_size, :target_storage_size_gib)).to eq(target_vm_size: "standard-4", target_storage_size_gib: 256)
        end
      end

      it "records the request of a database created before requests were recorded" do
        pg.update(requested_vm_size: nil, requested_storage_size_gib: nil)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          ha_type: "async",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.values.slice(:requested_vm_size, :requested_storage_size_gib)).to eq(requested_vm_size: "standard-2", requested_storage_size_gib: 128)
      end

      it "logs scale and high availability changes" do
        expect(Clog).to receive(:emit).with("Postgres database scale requested", {postgres_scale: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_vm_size: "standard-2",
          target_vm_size: "standard-8",
          current_storage_size_gib: 128,
          target_storage_size_gib: 256,
          current_vcpu_count: 2,
          target_vcpu_count: 16,
        }}).and_call_original
        expect(Clog).to receive(:emit).with("Postgres database high availability change requested", {postgres_ha_change: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_ha_type: "none",
          target_ha_type: "async",
          current_standby_count: 0,
          target_standby_count: 1,
          vcpu_count: 8,
          storage_size_gib: 256,
        }}).and_call_original

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
          storage_size: 256,
          ha_type: "async",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "logs vcpu and storage sizes when only high availability changes" do
        allow(Clog).to receive(:emit).and_call_original
        expect(Clog).not_to receive(:emit).with("Postgres database scale requested", anything)
        expect(Clog).to receive(:emit).with("Postgres database high availability change requested", {postgres_ha_change: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_ha_type: "none",
          target_ha_type: "sync",
          current_standby_count: 0,
          target_standby_count: 2,
          vcpu_count: 2,
          storage_size_gib: 128,
        }}).and_call_original

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          ha_type: "sync",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "does not log scale or high availability changes if the configuration is unchanged" do
        allow(Clog).to receive(:emit).and_call_original
        expect(Clog).not_to receive(:emit).with("Postgres database scale requested", anything)
        expect(Clog).not_to receive(:emit).with("Postgres database high availability change requested", anything)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          tags: [{key: "env", value: "prod"}],
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "clears storage auto-scale semaphores on a resize" do
        pg.incr_storage_auto_scale_action_performed_80
        pg.incr_storage_auto_scale_action_performed_85
        pg.incr_storage_auto_scale_action_performed_90

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-4",
          storage_size: 128,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        strand_id = pg.strand.id
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_80").count).to eq(0)
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_85").count).to eq(0)
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_90").count).to eq(0)
      end

      it "preserves existing init_script when not provided in patch request" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-2",
          storage_size: 128,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.init_script.init_script).to eq("sudo whoami")
      end

      it "can scale down storage if the requested size is enough for existing data" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 5, observed_at: Time.now)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(pg.reload.target_storage_size_gib).to eq(64)
      end

      it "does not scale down storage if the requested size is too small for existing data" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        expect(pg.representative_server).to receive(:storage_size_gib).and_return(128).at_least(:once)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 95, observed_at: Time.now)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(pg.reload.target_storage_size_gib).to eq(128)
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size", {"storage_size" => "Insufficient storage size is requested. It is only possible to reduce the storage size if the current usage is less than 80% of the requested size."})
      end

      it "returns error message if current usage is unknown" do
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-3",
        }.to_json

        expect(pg.reload.target_vm_size).to eq("standard-2")
        expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
      end

      it "blocks scale down if the disk usage observation is stale" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 5, observed_at: Time.now - PostgresServer::DISK_USAGE_MAX_AGE_SECONDS - 60)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics unavailable right now to verify scale down safety")
      end

      it "blocks scale down if there is no disk usage observation" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics unavailable right now to verify scale down safety")
        expect(pg.reload.target_storage_size_gib).to eq(128)
      end

      it "fails to update read replica" do
        pg.update(parent_id: pg.id)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-4",
        }.to_json

        expect(last_response).to have_api_error(400, "Read replicas cannot be modified directly! Please modify the parent database instead.")
      end

      it "read-replica" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "read-replica with a private subnet IPv4 range" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-range",
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "my-read-replica-with-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "read-replica inherits init_script from parent" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-init-script",
        }.to_json

        expect(last_response.status).to eq(200)

        replica = PostgresResource.first(name: "my-read-replica-with-init-script")
        expect(replica.init_script).not_to be_nil
        expect(replica.init_script.init_script).to eq("sudo whoami")
      end

      it "read-replica inherits and merges config from parent, storing its numbers as strings" do
        pg.update(
          user_config: {"max_connections" => 3000, "wal_level" => "replica"},
          pgbouncer_user_config: {"max_client_conn" => 150, "pool_mode" => "transaction"},
        )
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-config",
          pg_config: {"max_connections" => "3500"},
          pgbouncer_config: {"pool_mode" => "session"},
        }.to_json

        expect(last_response.status).to eq(200)

        replica = PostgresResource.first(name: "my-read-replica-with-config")
        expect(replica.user_config).to eq({"max_connections" => "3500", "wal_level" => "replica"})
        expect(replica.pgbouncer_user_config).to eq({"max_client_conn" => "150", "pool_mode" => "session"})
      end

      it "read-replica with tags" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        tags = [{"key" => "env", "value" => "test"}, {"key" => "team", "value" => "backend"}]
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-tags",
          tags:,
        }.to_json

        expect(last_response.status).to eq(200)

        created_replica = PostgresResource.first(name: "my-read-replica-with-tags")
        expect(created_replica.tags).to eq(tags)
      end

      it "read-replica rejects invalid config values" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-invalid-config",
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "read-replica rejects restart-sensitive params set below the primary's value" do
        pg.update(user_config: {"max_connections" => "500"})
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-low-config",
          pg_config: {"max_connections" => "100"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(PostgresResource.first(name: "my-read-replica-with-low-config")).to be_nil
      end

      it "fails read-replica creation if the parent is not ready" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        expect(project).to receive(:quota_available?).and_return(true)
        expect(pg).to receive(:ready_for_read_replica?).and_return(false)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response).to have_api_error(400, "Parent server is not ready for read replicas. There are no backups, yet.")
      end

      it "promote-read-replica" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        pg.update(parent_id: pg.id)
        create_minio_cluster_for_blob_storage
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote-read-replica"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).keys).to include("connection_string", "password", "firewall_rules", "read_replicas")
      end

      it "promote-read-replica via deprecated promote endpoint" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        pg.update(parent_id: pg.id)
        create_minio_cluster_for_blob_storage
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).keys).to include("connection_string", "password", "firewall_rules", "read_replicas")
      end

      it "fails to promote if not read_replica" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote-read-replica"

        expect(last_response).to have_api_error(400, "Non read replica servers cannot be promoted.")
      end

      it "firewall-rule" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule", {
          cidr: "0.0.0.0/24",
        }.to_json

        expect(JSON.parse(last_response.body)["cidr"]).to eq("0.0.0.0/24")
        expect(last_response.status).to eq(200)
      end

      it "firewall-rule pg ubid" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule", {
          cidr: "0.0.0.0/24",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "firewall-rule invalid cidr" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule", {
          cidr: "0.0.0",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: cidr", {"cidr" => "Invalid CIDR"})
      end

      it "firewall-rule edit" do
        fwr = pg.pg_firewall_rules.first
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{fwr.ubid}", {
          cidr: "0.0.0.0/1",
          description: "Updated rule",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(fwr.reload.cidr.to_s).to eq("0.0.0.0/1")
        expect(pg.pg_firewall_rules_dataset.all.select { it.cidr.to_s.start_with?("0.") }.map { [it.cidr.to_s, it.port_range.begin, it.description] })
          .to eq([["0.0.0.0/1", 5432, "Updated rule"], ["0.0.0.0/1", 6432, "Updated rule"]])
      end

      it "firewall-rule edit changes neither row when the twin's new CIDR is taken" do
        pg.customer_firewall.add_firewall_rule(cidr: "1.2.3.4/32", port_range: 6432..6432)
        fwr = pg.pg_firewall_rules.first
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{fwr.ubid}", {
          cidr: "1.2.3.4/32",
        }.to_json

        expect(last_response).to have_api_error(400, "cidr and port_range and firewall_id and protocol is already taken")
        expect(pg.pg_firewall_rules_dataset.all.map { [it.cidr.to_s, it.port_range.begin] })
          .to eq([["0.0.0.0/0", 5432], ["0.0.0.0/0", 6432], ["1.2.3.4/32", 6432], ["::/0", 5432], ["::/0", 6432]])
      end

      it "metric-destination" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", {
          url: "https://example.com",
          username: "username",
          password: "password",
        }.to_json

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(JSON.parse(last_response.body)).to eq({"id" => md.ubid, "auth_methods" => ["basic_auth"], "username" => "username", "url" => "https://example.com"})
      end

      it "metric-destination invalid url" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", {
          url: "-",
          username: "username",
          password: "password",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("Invalid URL scheme. Only https URLs are supported.")
      end

      def post_metric_destination(params)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", params.to_json
      end

      def metric_destination_error
        expect(last_response.status).to eq(400)
        JSON.parse(last_response.body)["error"]["details"]
      end

      it "metric-destination with bearer token" do
        post_metric_destination(url: "https://example.com", options: {authorization: {credentials: "my_token"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to be_nil
        expect(md.password).to be_nil
        expect(md.options).to eq({"authorization" => {"credentials" => "my_token"}})
      end

      it "metric-destination with headers only" do
        post_metric_destination(url: "https://example.com", options: {headers: {"X-Scope-OrgID" => "tenant1"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to be_nil
        expect(md.options).to eq({"headers" => {"X-Scope-OrgID" => "tenant1"}})
      end

      it "metric-destination with basic auth and headers" do
        post_metric_destination(url: "https://example.com", username: "username", password: "password",
          options: {headers: {"X-Scope-OrgID" => "tenant1"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to eq("username")
        expect(md.options).to eq({"headers" => {"X-Scope-OrgID" => "tenant1"}})
      end

      it "metric-destination without any credentials" do
        post_metric_destination(url: "https://example.com")

        expect(metric_destination_error["options"]).to eq("no credentials given, set username and password, options.authorization, or options.headers")
      end

      it "metric-destination with empty headers and no other credentials" do
        post_metric_destination(url: "https://example.com", options: {headers: {}})

        expect(metric_destination_error["options"]).to eq("no credentials given, set username and password, options.authorization, or options.headers")
      end

      it "metric-destination with username but no password" do
        post_metric_destination(url: "https://example.com", username: "username")

        expect(metric_destination_error["username"]).to eq("must be set together with password")
      end

      it "metric-destination combining basic auth with authorization" do
        post_metric_destination(url: "https://example.com", username: "username", password: "password",
          options: {authorization: {credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization cannot be combined with username and password")
      end

      it "metric-destination with unsupported options key" do
        expect {
          post_metric_destination(url: "https://example.com", options: {oauth2: {client_id: "id"}})
        }.to raise_error(Committee::InvalidRequest, /options does not define properties: oauth2/)
      end

      it "metric-destination with malformed authorization" do
        expect {
          post_metric_destination(url: "https://example.com", options: {authorization: {type: "Bearer"}})
        }.to raise_error(Committee::InvalidRequest, /authorization missing required parameters: credentials/)
      end

      it "metric-destination with null authorization" do
        expect {
          post_metric_destination(url: "https://example.com", options: {authorization: nil})
        }.to raise_error(Committee::InvalidRequest, /authorization does not allow null values/)
      end

      it "metric-destination with empty credentials" do
        expect {
          post_metric_destination(url: "https://example.com", options: {authorization: {credentials: ""}})
        }.to raise_error(Committee::InvalidRequest, /credentials "" is shorter than min length/)
      end

      it "metric-destination with blank authorization type" do
        post_metric_destination(url: "https://example.com", options: {authorization: {type: " ", credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization.type must be a non-empty string")
      end

      it "metric-destination with basic authorization type" do
        post_metric_destination(url: "https://example.com", options: {authorization: {type: "Basic", credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization.type cannot be basic, set username and password instead")
      end

      it "metric-destination with null headers" do
        expect {
          post_metric_destination(url: "https://example.com", username: "username", password: "password", options: {headers: nil})
        }.to raise_error(Committee::InvalidRequest, /headers does not allow null values/)
      end

      it "metric-destination setting a prometheus remote_write version header" do
        post_metric_destination(url: "https://example.com", options: {headers: {"X-Prometheus-Remote-Write-Version" => "0.1.0"}})

        expect(metric_destination_error["options"]).to eq("options.headers cannot set X-Prometheus-Remote-Write-Version")
      end

      it "metric-destination with non-string header values" do
        expect {
          post_metric_destination(url: "https://example.com", options: {headers: {"X-Scope-OrgID" => 1}})
        }.to raise_error(Committee::InvalidRequest, /headers\/additionalProperties expected string, but received Integer: 1/)
      end

      it "metric-destination setting a header prometheus reserves" do
        post_metric_destination(url: "https://example.com", options: {headers: {"Authorization" => "Bearer my_token"}})

        expect(metric_destination_error["options"]).to eq("options.headers cannot set Authorization")
      end

      it "log-destination (syslog)" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("type" => "syslog", "url" => "tcp://logs.example.com:6514")
      end

      it "log-destination (otlp)" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "nr",
          type: "otlp",
          url: "https://otlp.nr-data.net",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("type" => "otlp", "url" => "https://otlp.nr-data.net")
      end

      def post_log_destination(params)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", params.to_json
      end

      it "log-destination (otlp) with headers" do
        post_log_destination(name: "nr", type: "otlp", url: "https://otlp.nr-data.net", options: {headers: {"api-key" => "secret"}})

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).not_to have_key("options")
        expect(pg.log_destinations.first.options).to eq({"headers" => {"api-key" => "secret"}})
      end

      it "log-destination (syslog) with headers" do
        post_log_destination(name: "graylog", type: "syslog", url: "tcp://logs.example.com:6514", options: {headers: {"api-key" => "secret"}})

        expect(last_response).to have_api_error(400, "Validation failed for following fields: options", {"options" => "options may only contain 'structured_data' for syslog"})
      end

      it "log-destination with structured data that is not a map of maps" do
        expect {
          post_log_destination(name: "graylog", type: "syslog", url: "tcp://logs.example.com:6514", options: {structured_data: {"token@41058" => "my-token"}})
        }.to raise_error(Committee::InvalidRequest, /structured_data\/additionalProperties expected object, but received String: "my-token"/)
      end

      it "log-destination invalid syslog port" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:99999",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("port must be between 1 and 65535")
      end

      it "log-destination invalid otlp url scheme" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "otlp",
          url: "http://insecure.example.com",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("Invalid URL scheme. Only https URLs are supported.")
      end

      it "restore" do
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: restore_target.to_datetime.rfc3339,
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "restore with a private subnet IPv4 range" do
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-range",
          restore_target: restore_target.to_datetime.rfc3339,
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "restored-pg-with-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "restore inherits init_script from parent" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-init-script",
          restore_target: restore_target.to_datetime.rfc3339,
        }.to_json

        expect(last_response.status).to eq(200)

        restored = PostgresResource.first(name: "restored-pg-with-init-script")
        expect(restored.init_script).not_to be_nil
        expect(restored.init_script.init_script).to eq("sudo whoami")
      end

      it "restore inherits and merges config from parent, storing its numbers as strings" do
        pg.update(
          user_config: {"max_connections" => 3000, "wal_level" => "replica"},
          pgbouncer_user_config: {"max_client_conn" => 150, "pool_mode" => "transaction"},
        )
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-config",
          restore_target: restore_target.to_datetime.rfc3339,
          pg_config: {"max_connections" => "3500"},
          pgbouncer_config: {"pool_mode" => "session"},
        }.to_json

        expect(last_response.status).to eq(200)

        restored = PostgresResource.first(name: "restored-pg-with-config")
        expect(restored.user_config).to eq({"max_connections" => "3500", "wal_level" => "replica"})
        expect(restored.pgbouncer_user_config).to eq({"max_client_conn" => "150", "pool_mode" => "session"})
      end

      it "restore invalid target" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: Time.now.utc.to_datetime.rfc3339,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: restore_target")
      end

      it "rejects restoring with invalid config" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-invalid-config",
          restore_target: Time.now.utc.to_datetime.rfc3339,
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "reset password" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "reset password also updates read replica records" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.superuser_password).to eq("DummyPassword123")
        expect(replica.reload.superuser_password).to eq("DummyPassword123")
      end

      it "reset password does not touch promoted children" do
        promoted = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-promoted",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject
        promoted.update(restore_target: Time.now)
        original_password = promoted.superuser_password

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(promoted.reload.superuser_password).to eq(original_password)
      end

      it "reset password invalid restore" do
        pg.update(parent_id: "cde85384-4cf1-8ad0-aeb0-639f2ad94870")

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response).to have_api_error(400, "Superuser password cannot be updated for read replicas!")
      end

      it "invalid password" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "dummy",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: password")
      end

      it "reset password ubid" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "can set maintenance window" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: "9",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to eq(9)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 12,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to eq(12)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window"

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to be_nil

        pg.update(maintenance_window_start_at: 12)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: nil,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["maintenance_window_start_at"]).to be_nil
        expect(pg.reload.maintenance_window_start_at).to be_nil

        expect do
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
            maintenance_window_start_at: 24,
          }.to_json
        end.to raise_error(Committee::InvalidRequest, /maintenance_window_start_at 24 is more than maximum value/)

        expect do
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
            maintenance_window_start_at: -1,
          }.to_json
        end.to raise_error(Committee::InvalidRequest, /maintenance_window_start_at -1 is less than minimum value/)
        expect(pg.reload.maintenance_window_start_at).to be_nil
      end

      it "can set maintenance window days" do
        project.set_ff_postgres_enable_maintenance_window_days(true)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 9,
          maintenance_window_days: ["mon", "wed"],
        }.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["maintenance_window_days"]).to eq(["mon", "wed"])
        pg.reload
        expect(pg.maintenance_window_days_bitmask).to eq((1 << 0) | (1 << 2))

        # Full-replace semantics: omitting the new fields resets them.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 9,
        }.to_json

        expect(last_response.status).to eq(200)
        pg.reload
        expect(pg.maintenance_window_days_bitmask).to eq(0)

        # Days without a start hour are meaningless, so the window being unset clears them.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_days: ["mon"],
        }.to_json

        expect(last_response.status).to eq(200)
        pg.reload
        expect(pg.maintenance_window_start_at).to be_nil
        expect(pg.maintenance_window_days_bitmask).to eq(0)

        # Invalid day names are rejected by the OpenAPI enum at the request boundary.
        expect {
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
            maintenance_window_days: ["funday"],
          }.to_json
        }.to raise_error(Committee::InvalidRequest, /isn't part of the enum/)
      end

      it "accepts empty maintenance window days without the feature enabled" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 9,
          maintenance_window_days: [],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("maintenance_window_start_at", "maintenance_window_days")).to eq("maintenance_window_start_at" => 9, "maintenance_window_days" => [])
        expect(pg.reload.maintenance_window_start_at).to eq(9)
      end

      it "returns an error when maintenance window days are set without the feature enabled" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_days: ["mon"],
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Maintenance window days are not enabled for this project.")
      end

      describe "set-backup-schedule" do
        let(:path) { "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-backup-schedule" }

        before { project.set_ff_postgres_backup_schedule(true) }

        it "documents the period options of the model in the openapi enum" do
          operation = Clover::OPENAPI.raw_schema.dig("paths", "/project/{project_id}/location/{location}/postgres/{postgres_database_reference}/set-backup-schedule", "post")
          enum = operation.dig("requestBody", "content", "application/json", "schema", "properties", "backup_period_hours", "enum")
          expect(enum).to eq(PostgresTimeline::BACKUP_PERIOD_HOURS_OPTIONS)
        end

        it "is not found without the feature flag" do
          project.set_ff_postgres_backup_schedule(false)

          post path, {backup_retention_days: 14}.to_json

          expect(last_response).to have_api_error(404)
          expect(JSON.parse(get("/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}").body)).not_to have_key("backup_retention_days")
        end

        it "sets each field and leaves omitted ones unchanged" do
          pg.timeline.update(latest_backup_started_at: Time.now)
          post path, {backup_period_hours: 12, backup_window_start_at: 3, backup_retention_days: 14}.to_json

          expect(last_response.status).to eq(200)
          body = JSON.parse(last_response.body)
          expect(body).to include("backup_period_hours" => 12, "backup_window_start_at" => 3, "backup_retention_days" => 14)
          expect(Time.parse(body["latest_backup_started_at"])).to be_within(5).of(Time.now)
          expect(Time.parse(body["next_backup_at"])).to be > Time.now
          timeline = pg.timeline.reload
          expect([timeline.backup_period_hours, timeline.backup_window_start_at, timeline.backup_retention_days]).to eq([12, 3, 14])

          post path, {backup_period_hours: 24}.to_json

          expect(last_response.status).to eq(200)
          timeline.reload
          expect([timeline.backup_period_hours, timeline.backup_window_start_at, timeline.backup_retention_days]).to eq([24, 3, 14])
        end

        it "clears the start hour when it is null" do
          pg.timeline.update(backup_window_start_at: 3)

          post path, {backup_window_start_at: nil}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_window_start_at).to be_nil
        end

        it "refreshes the lifecycle policy" do
          post path, {backup_retention_days: 20}.to_json

          expect(last_response.status).to eq(200)
          expect(Semaphore.where(strand_id: pg.timeline.id, name: "refresh_lifecycle_policy").count).to eq(1)
        end

        it "rejects invalid values" do
          [
            {backup_window_start_at: 24},
            {backup_retention_days: 36},
          ].each do |params|
            post path, params.to_json

            expect(last_response.status).to eq(400)
            expect(JSON.parse(last_response.body)["error"]["type"]).to eq("InvalidRequest")
          end
          expect(pg.timeline.reload.backup_period_hours).to eq(24)
        end

        it "allows periods longer than 24 hours only with the long period flag" do
          post path, {backup_period_hours: 48}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: backup_period_hours", {"backup_period_hours" => "must be one of 6, 8, 12, 24"})
          expect(pg.timeline.reload.backup_period_hours).to eq(24)

          project.set_ff_postgres_backup_long_period(true)
          post path, {backup_period_hours: 48}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_period_hours).to eq(48)

          project.set_ff_postgres_backup_long_period(false)
          post path, {backup_period_hours: 48, backup_retention_days: 10}.to_json
          expect(last_response.status).to eq(200)
          post path, {backup_period_hours: 8}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_period_hours).to eq(8)
        end

        it "rejects a request without any schedule field" do
          post path, {}.to_json

          expect(last_response).to have_api_error(400, "Must provide at least one of backup_period_hours, backup_window_start_at, or backup_retention_days.")
        end

        it "rejects databases that are not primary" do
          pg.representative_server.update(timeline_access: "fetch")

          post path, {backup_retention_days: 20}.to_json

          expect(last_response).to have_api_error(400, "Backup schedule can only be set on the primary database.")
          expect(pg.timeline.reload.backup_retention_days).to eq(7)
        end
      end

      it "invalid payment" do
        expect(Config).to receive(:stripe_secret_key).and_return("secret_key")

        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: billing_info")
      end
    end

    describe "metrics" do
      let(:prj) { Project.create_with_id("1d7edb2f-c1b8-4d28-b7a6-4226b5855e7d", name: "vm-project") }
      let(:vmr) { instance_double(VictoriaMetricsResource, project_id: prj.id) }
      let(:vm_server) { instance_double(VictoriaMetricsServer, client: tsdb_client) }
      let(:tsdb_client) { instance_double(VictoriaMetrics::Client) }

      before do
        allow(Config).to receive(:postgres_service_project_id).and_return(prj.id)
        allow(VictoriaMetricsResource).to receive(:first).with(project_id: prj.id).and_return(vmr)
        allow(vmr).to receive(:servers_dataset).and_return([vm_server])
        allow(VictoriaMetricsResource).to receive(:client_for_project).and_return(tsdb_client)
        allow(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
      end

      it "returns metrics for the specified time range" do
        query_result = [
          {
            "values" => [[1619712000, "10.5"], [1619715600, "12.3"]],
            "labels" => {"instance" => "test-instance"},
          },
        ]

        expect(tsdb_client).to receive(:query_range).and_return(query_result)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].first["name"]).to eq("CPU Usage")
        expect(response_body["metrics"].first["series"]).to be_an(Array)
      end

      it "returns all metrics when no name is specified" do
        query_result = [
          {
            "values" => [[1619712000, "10.5"], [1619715600, "12.3"]],
            "labels" => {"instance" => "test-instance"},
          },
        ]

        num_time_series = Metrics::POSTGRES_METRICS.values.sum { |metric| metric.series.count }

        expect(tsdb_client).to receive(:query_range).exactly(num_time_series).times.and_return(query_result)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].size).to eq(Metrics::POSTGRES_METRICS.size)
      end

      it "fails when end timestamp is before start timestamp" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24).xmlschema,
          end: (Time.now.utc - 60 * 60 * 24 * 2).xmlschema,
        }

        query_str = URI.encode_www_form(query_params)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("End timestamp must be greater than start timestamp")
      end

      it "fails when time range is too large" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24 * 32).xmlschema,
          end: Time.now.utc.xmlschema,
        }
        query_str = URI.encode_www_form(query_params)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Maximum time range is 31 days")
      end

      it "fails when start timestamp is too old" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24 * 32).xmlschema,
          end: (Time.now.utc - 60 * 60 * 24 * 31).xmlschema,
        }
        query_str = URI.encode_www_form(query_params)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Cannot query metrics older than 31 days")
      end

      it "fails when metric name is invalid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=invalid_metric"

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Invalid metric name")
      end

      it "returns 404 when victoria_metrics client is not available" do
        expect(PostgresServer).to receive(:victoria_metrics_client).and_return(nil)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(404)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics are not configured for this instance")
      end

      it "uses local victoria-metrics client in development mode" do
        allow(Config).to receive(:development?).and_return(true)
        allow(VictoriaMetricsResource).to receive(:first).with(project_id: prj.id).and_return(nil)
        allow(VictoriaMetrics::Client).to receive(:new).and_return(tsdb_client)
        expect(tsdb_client).to receive(:query_range).at_least(:once).and_return([])
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["metrics"]).not_to be_empty
      end

      it "handles empty metrics data properly" do
        expect(tsdb_client).to receive(:query_range).and_return([])
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].first["series"]).to be_empty
      end

      it "handles client errors gracefully for multi-metric queries" do
        expect(tsdb_client).to receive(:query_range).at_least(:once).and_raise(VictoriaMetrics::ClientError.new("Test error"))
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["metrics"]).to be_an(Array)
      end

      it "returns error for client errors with single metric queries" do
        expect(tsdb_client).to receive(:query_range).and_raise(VictoriaMetrics::ClientError.new("Test error"))
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(500)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Internal error while querying metrics")
      end
    end

    describe "show" do
      it "success" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(pg.name)
        expect(JSON.parse(last_response.body)["connection_string"]).to eq(pg.connection_string)
        expect(JSON.parse(last_response.body)["private_connection_string"]).to eq(pg.private_connection_string)
      end

      it "names the private subnet and firewall the database uses" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("private_subnet_id", "firewall_id")).to eq("private_subnet_id" => pg.private_subnet.ubid, "firewall_id" => pg.customer_firewall.ubid)
      end

      it "lists each firewall rule once, by its 5432 row" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        ids = pg.pg_firewall_rules_dataset.where(port_range: Sequel.pg_range(5432..5432)).map(&:ubid)
        expect(JSON.parse(last_response.body)["firewall_rules"].map { it.values_at("id", "cidr", "port") }).to eq([[ids[0], "0.0.0.0/0", 5432], [ids[1], "::/0", 5432]])
      end

      it "shows a null firewall_id once the firewall is detached from the private subnet" do
        pg.customer_firewall.remove_all_private_subnets

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body.slice("private_subnet_id", "firewall_id")).to eq("private_subnet_id" => pg.private_subnet.ubid, "firewall_id" => nil)
        expect(body["firewall_rules"]).to eq([])
      end

      it "success with destinations, a read replica and restore times" do
        md = PostgresMetricDestination.create(postgres_resource_id: pg.id, url: "https://metrics.example.com", username: "user", password: "pass")
        ld = PostgresLogDestination.create(postgres_resource_id: pg.id, name: "graylog", type: "syslog", url: "tcp://logs.example.com:6514")
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject
        backup_at = Time.now - 60 * 60
        pg.timeline.update(cached_earliest_backup_at: backup_at)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["metric_destinations"]).to eq([{"id" => md.ubid, "auth_methods" => ["basic_auth"], "username" => "user", "url" => "https://metrics.example.com"}])
        expect(body["log_destinations"]).to eq([{"id" => ld.ubid, "name" => "graylog", "type" => "syslog", "url" => "tcp://logs.example.com:6514"}])
        expect(body["read_replicas"].map { it.slice("id", "read_replica", "parent") }).to eq([{"id" => replica.ubid, "read_replica" => true, "parent" => pg.path}])
        expect(body["earliest_restore_time"]).to eq((backup_at + 5 * 60).utc.iso8601)
        expect(body).to have_key("latest_restore_time")
      end

      it "success for a read replica, which has no restore times" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject

        get "/project/#{project.ubid}/location/#{replica.display_location}/postgres/#{replica.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body).to include("read_replica" => true, "primary" => false)
        expect(body.keys).not_to include("earliest_restore_time", "latest_restore_time")
      end

      it "success without the maintenance window days flag" do
        pg.update(maintenance_window_start_at: 9)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("maintenance_window_start_at", "maintenance_window_days")).to eq("maintenance_window_start_at" => 9, "maintenance_window_days" => [])
      end

      it "success without the maintenance window days flag, showing days stored while it was on" do
        pg.update(maintenance_window_start_at: 9, maintenance_window_days_bitmask: PostgresResource.maintenance_window_days_mask(["tue"]))

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["maintenance_window_days"]).to eq(["tue"])
      end

      it "success with the maintenance window days flag" do
        project.set_ff_postgres_enable_maintenance_window_days(true)
        pg.update(maintenance_window_start_at: 9, maintenance_window_days_bitmask: PostgresResource.maintenance_window_days_mask(["mon", "thu"]))

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["maintenance_window_days"]).to eq(["mon", "thu"])
      end

      it "checks the detailed part of the response against the schema" do
        expect(Serializers::Postgres).to receive(:serialize_internal).and_wrap_original { |m, *args| m.call(*args).merge(undocumented: true) }

        expect {
          get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        }.to raise_error(Committee::InvalidResponse, /does not define properties: undocumented/)
      end

      it "checks the metric destinations in the response against the schema" do
        PostgresMetricDestination.create(postgres_resource_id: pg.id, url: "https://metrics.example.com", username: "user", password: "pass")
        expect(Serializers::Postgres).to receive(:serialize_internal).and_wrap_original do |m, *args|
          body = m.call(*args)
          body[:metric_destinations] = body[:metric_destinations].map { it.merge(password: "pass") }
          body
        end

        expect {
          get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        }.to raise_error(Committee::InvalidResponse, /does not define properties: password/)
      end

      it "success ubid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(pg.name)
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/not-exists-pg"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "not found with valid looking but invalid ubid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/pgg54eqqv6q26kgqrszmkypn7g"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "returns error for firewall rules if customer firewall was deleted or detached" do
        pg.customer_firewall.remove_all_private_subnets
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response).to have_api_error(400, "PostgreSQL firewall was deleted, manage firewall rules using an appropriate firewall on the #{pg.ubid}-subnet private subnet (id: #{pg.private_subnet.ubid})")
      end

      it "show firewall lists each rule once, by its 5432 row" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        ids = pg.pg_firewall_rules_dataset.where(port_range: Sequel.pg_range(5432..5432)).map(&:ubid)
        expect(body["items"].map { it.values_at("id", "cidr", "port", "description") }).to eq([[ids[0], "0.0.0.0/0", 5432, ""], [ids[1], "::/0", 5432, ""]])
        expect(body["count"]).to eq(2)
      end

      it "does not include firewall rules for port ranges other than only 5432 or only 6432" do
        pg.customer_firewall.add_firewall_rule(cidr: "1.2.3.4/32", port_range: 22..22)
        pg.customer_firewall.add_firewall_rule(cidr: "2.2.3.4/32", port_range: 5432..6432)
        pg.customer_firewall.add_firewall_rule(cidr: "3.2.3.4/32", port_range: 6432..16432)
        pg.customer_firewall.add_firewall_rule(cidr: "4.2.3.4/32", port_range: 5432..5432, description: "my-host")
        pg.customer_firewall.add_firewall_rule(cidr: "5.2.3.4/32", port_range: 6432..6432)
        pg.customer_firewall.add_firewall_rule(cidr: "0.0.0.0/0", port_range: 6432..6432, protocol: "udp")
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["items"].map { it.values_at("cidr", "port", "description") }).to eq([
          ["0.0.0.0/0", 5432, ""],
          ["0.0.0.0/0", 6432, ""],
          ["4.2.3.4/32", 5432, "my-host"],
          ["5.2.3.4/32", 6432, ""],
          ["::/0", 5432, ""],
        ])
        expect(body["count"]).to eq(5)
      end

      it "firewall-rule" do
        fwr = pg.pg_firewall_rules.first
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{fwr.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("id" => fwr.ubid, "cidr" => "0.0.0.0/0", "port" => 5432, "description" => "")
      end

      it "firewall-rule by the id of its 6432 twin" do
        twin = pg.pg_firewall_rules_dataset.first(cidr: "0.0.0.0/0", port_range: Sequel.pg_range(6432..6432))
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{twin.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("id" => twin.ubid, "cidr" => "0.0.0.0/0", "port" => 6432, "description" => "")
      end

      it "firewall-rule not exist" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/fr000000000000000000000000"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "metric-destination" do
        md = PostgresMetricDestination.create(postgres_resource_id: pg.id, url: "https://metrics.example.com", username: "user", password: "pass")
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/#{md.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("id" => md.ubid, "auth_methods" => ["basic_auth"], "username" => "user", "url" => "https://metrics.example.com")
      end

      it "metric-destination not exist" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/et000000000000000000000000"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "log-destination" do
        ld = PostgresLogDestination.create(postgres_resource_id: pg.id, name: "graylog", type: "syslog", url: "tcp://logs.example.com:6514")
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/#{ld.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("id" => ld.ubid, "name" => "graylog", "type" => "syslog", "url" => "tcp://logs.example.com:6514")
      end

      it "log-destination not exist" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/1d000000000000000000000000"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end
    end

    describe "rename" do
      it "answers with the detailed database" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/rename", {name: "new-name"}.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["name"]).to eq("new-name")
        expect(body["connection_string"]).to eq(pg.reload.connection_string)
        expect(body.keys).to include("password", "hostname", "primary", "firewall_rules", "read_replicas")
      end
    end

    describe "ca-certificates" do
      it "cannot download ca-certificates if not ready" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"
        expect(last_response.status).to eq(404)
      end

      it "can download ca-certificates when ready" do
        pg.update(root_cert_1: "root_cert_1", root_cert_2: "root_cert_2")

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"
        expect(last_response.status).to eq(200)
        header "Content-Type", "application/x-pem-file"
        header "Content-Disposition", "attachment; filename=\"#{pg.name}.pem\""
        expect(last_response.body).to eq("root_cert_1\nroot_cert_2")
      end
    end

    describe "create-client-cert-keypair" do
      before do
        pg.root_cert_1, pg.root_cert_key_1 = Util.create_root_certificate(common_name: "#{pg.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
        pg.root_cert_2, pg.root_cert_key_2 = Util.create_root_certificate(common_name: "#{pg.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
        pg.client_root_cert_1, pg.client_root_cert_key_1 = Util.create_root_certificate(common_name: "#{pg.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
        pg.client_root_cert_2, pg.client_root_cert_key_2 = Util.create_root_certificate(common_name: "#{pg.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
        pg.save_changes
      end

      it "can download custom keypair" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "name",
          duration: 3600,
        }.to_json
        expect(last_response.status).to eq(200)
        header "Content-Type", "application/x-pem-file"
        header "Content-Disposition", "attachment; filename=\"name.pem\""
        cert = OpenSSL::X509::Certificate.new(last_response.body)
        expect(cert.subject.to_s).to eq("/C=US/O=None/CN=name")
      end

      it "rejects reserved names" do
        %w[postgres ubi_replication].freeze.each do
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
            common_name: "postgres",
            duration: 3600,
          }.to_json
          expect(last_response).to have_api_error(400, "Common Name must not be postgres or ubi_replication.")
        end
      end

      it "rejects duration over 366 days" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "name",
          duration: 60 * 60 * 24 * 366 + 1,
        }.to_json
        expect(last_response).to have_api_error(400, "Certificate expiry should be less than 367 days.")
      end

      it "rejects invalid common name" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "pound#",
          duration: 3600,
        }.to_json
        expect(last_response).to have_api_error(400, "Common Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters.")
      end

      it "rejects common names longer than 64 characters" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "a" * 65,
          duration: 3600,
        }.to_json
        expect(last_response).to have_api_error(400, "Common Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters.")
      end
    end

    describe "cert_auth_users endpoints" do
      it "adds or removes requested user to cert_auth_users" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq(["test"])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq(["test"])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/remove-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq([])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/remove-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq([])
      end

      it "rejects names that would inject pg_hba.conf rules" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "u\nhost all all 0.0.0.0/0 trust",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters."})
        expect(pg.reload.cert_auth_users).to eq([])
      end

      it "rejects postgres, ubi_replication, and all names" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "all",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "Name must not be postgres, ubi_replication, or all."})
        expect(pg.reload.cert_auth_users).to eq([])
      end
    end

    describe "delete" do
      it "success" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be true
      end

      it "success ubid" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be true
      end

      it "not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/foo-name"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be false
      end

      it "firewall-rule" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{pg.pg_firewall_rules.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "firewall-rule ubid" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule/#{pg.pg_firewall_rules.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "firewall-rule deletes the twin, so the CIDR can be added again" do
        pg.customer_firewall.add_firewall_rule(cidr: "0.0.0.0/0", port_range: 5432..5432, protocol: "udp")
        fwr = pg.pg_firewall_rules_dataset.all.find { it.cidr.to_s == "0.0.0.0/0" && it.port_range.begin == 6432 }
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{fwr.ubid}"

        expect(last_response.status).to eq(204)
        expect(pg.pg_firewall_rules_dataset.all.map { [it.cidr.to_s, it.protocol] }).to eq([["0.0.0.0/0", "udp"], ["::/0", "tcp"], ["::/0", "tcp"]])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule", {
          cidr: "0.0.0.0/0",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.pg_firewall_rules_dataset.count).to eq(5)
      end

      it "firewall-rule not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/fr000000000000000000000000"

        expect(last_response.status).to eq(204)
      end

      it "metric-destination" do
        PostgresMetricDestination.create(
          postgres_resource_id: pg.id,
          url: "https://example.com",
          username: "username",
          password: "password",
        )
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/#{pg.metric_destinations.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "metric-destination not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/et000000000000000000000000"

        expect(last_response.status).to eq(204)
      end

      it "log-destination" do
        ld = PostgresLogDestination.create(
          postgres_resource_id: pg.id,
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        )
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/#{ld.ubid}"

        expect(last_response.status).to eq(204)
        expect(PostgresLogDestination[ld.id]).to be_nil
      end

      it "log-destination not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/1d000000000000000000000000"

        expect(last_response.status).to eq(204)
      end
    end

    describe "config" do
      it "read" do
        pg.update(user_config: {"max_connections" => "100"}, pgbouncer_user_config: {"max_client_conn" => "100"})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "100"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100"})
        expect(response_body["default_pg_config"]).to include("shared_buffers", "work_mem", "max_connections", "effective_cache_size")
      end

      it "returns stored numbers as strings, and stores them as strings on the next update" do
        pg.update(user_config: {"max_connections" => 100, "work_mem" => "8MB"}, pgbouncer_user_config: {"max_client_conn" => 100})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config"
        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "100", "work_mem" => "8MB"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100"})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "100", "work_mem" => "8MB"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100"})

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"work_mem" => "16MB"},
        }.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["message"]).to be_nil
        expect(pg.reload.user_config).to eq({"max_connections" => "100", "work_mem" => "16MB"})
        expect(pg.pgbouncer_user_config).to eq({"max_client_conn" => "100"})
      end

      it "stores a number sent to the full update as a string" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"max_connections" => 200, "ubicloud.shared_memory_percent" => 50},
          pgbouncer_config: {"max_client_conn" => 300},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("pg_config", "pgbouncer_config")).to eq(
          "pg_config" => {"max_connections" => "200", "ubicloud.shared_memory_percent" => "50"},
          "pgbouncer_config" => {"max_client_conn" => "300"},
        )
        expect(pg.reload.user_config).to eq({"max_connections" => "200", "ubicloud.shared_memory_percent" => "50"})
        expect(pg.pgbouncer_user_config).to eq({"max_client_conn" => "300"})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config"
        expect(JSON.parse(last_response.body)["pg_config"]).to eq({"max_connections" => "200", "ubicloud.shared_memory_percent" => "50"})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        expect(JSON.parse(last_response.body).slice("pg_config", "pgbouncer_config")).to eq(
          "pg_config" => {"max_connections" => "200", "ubicloud.shared_memory_percent" => "50"},
          "pgbouncer_config" => {"max_client_conn" => "300"},
        )
      end

      it "full update" do
        pg.update(user_config: {"max_connections" => "100"}, pgbouncer_user_config: {"max_client_conn" => "100"})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"archive_mode" => "on"},
          pgbouncer_config: {"admin_users" => "postgres"},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"archive_mode" => "on"})
        expect(response_body["pgbouncer_config"]).to eq({"admin_users" => "postgres"})
        expect(response_body["message"]).to include("require a database restart to take effect")
        expect(response_body["message"]).to include("max_connections")

        expect(pg.reload.user_config).to eq({"archive_mode" => "on"})
        expect(pg.reload.pgbouncer_user_config).to eq({"admin_users" => "postgres"})
      end

      it "rejects ubicloud.shared_memory_percent above what the server's memory allows" do
        # standard-2 has 8 GiB, so the ceiling is 50 rather than the schema's 75.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "75"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.ubicloud.shared_memory_percent")
        expect(JSON.parse(last_response.body).dig("error", "details", "pg_config.ubicloud.shared_memory_percent")).to eq("must be at most 50 on a server with 8 GiB of memory")
        expect(pg.reload.user_config).to eq({})
      end

      it "accepts ubicloud.shared_memory_percent at the ceiling for the server's memory" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "50"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.user_config).to eq({"ubicloud.shared_memory_percent" => "50"})
      end

      it "reports the schema range error rather than the memory ceiling when both would apply" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "90"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.ubicloud.shared_memory_percent")
        expect(JSON.parse(last_response.body).dig("error", "details", "pg_config.ubicloud.shared_memory_percent")).to eq(["must be between 25 and 75"])
        expect(pg.reload.user_config).to eq({})
      end

      it "full update without restart-requiring changes does not include restart message" do
        pg.update(user_config: {"work_mem" => "8MB"}, pgbouncer_user_config: {})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"work_mem" => "16MB"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["message"]).to be_nil
      end

      it "full update with only pgbouncer changes does not include restart message" do
        pg.update(user_config: {}, pgbouncer_user_config: {"max_client_conn" => "100"})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {},
          pgbouncer_config: {"max_client_conn" => "200"},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "200"})
        expect(response_body["message"]).to be_nil
      end

      it "partial update" do
        pg.update(user_config: {"max_connections" => "100", "default_transaction_isolation" => "serializable", "archive_mode" => "on"}, pgbouncer_user_config: {"max_client_conn" => "100", "pool_mode" => "session"})
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"archive_mode" => "on", "max_connections" => "120", "default_transaction_isolation" => nil},
          pgbouncer_config: {"admin_users" => "postgres", "pool_mode" => nil},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "120", "archive_mode" => "on"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100", "admin_users" => "postgres"})
        expect(response_body["message"]).to include("require a database restart to take effect: max_connections")

        expect(pg.reload.user_config).to eq({"max_connections" => "120", "archive_mode" => "on"})
        expect(pg.reload.pgbouncer_user_config).to eq({"max_client_conn" => "100", "admin_users" => "postgres"})
      end

      it "partial update of pgbouncer_config alone" do
        pg.update(user_config: {"max_connections" => "100"}, pgbouncer_user_config: {"max_client_conn" => "100"})
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pgbouncer_config: {"max_client_conn" => "200"},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.user_config).to eq({"max_connections" => "100"})
        expect(pg.pgbouncer_user_config).to eq({"max_client_conn" => "200"})
      end

      it "partial update with an empty body" do
        expect {
          patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {}.to_json
        }.to raise_error(Committee::InvalidRequest, /less than minProperties/)
      end

      it "rejects increasing a restart-sensitive param beyond a read replica's value" do
        pg.update(user_config: {"max_connections" => "100"})
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-config-test",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
          user_config: {"max_connections" => "100"},
        ).subject

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"max_connections" => "200"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(pg.reload.user_config).to eq({"max_connections" => "100"})
        expect(replica.reload.user_config).to eq({"max_connections" => "100"})
      end

      it "rejects decreasing a read replica's restart-sensitive param below the primary's value" do
        pg.update(user_config: {"max_connections" => "200"})
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-config-test-2",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
          user_config: {"max_connections" => "200"},
        ).subject

        post "/project/#{project.ubid}/location/#{replica.display_location}/postgres/#{replica.name}/config", {
          pg_config: {"max_connections" => "100"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(replica.reload.user_config).to eq({"max_connections" => "200"})
      end
    end

    describe "upgrade" do
      before do
        allow(pg.representative_server).to receive(:version).and_return("16")
      end

      it "success post" do
        old_pg_version = pg.version.to_i
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["upgrade_status"]).to eq("running")
        expect(response["current_version"]).to eq(pg.version)
        expect(response["target_version"]).to eq(pg.reload.target_version)
        expect(pg.reload.target_version.to_i).to eq(old_pg_version + 1)
      end

      it "upgrades to target_version when it is the next version, and does nothing when resent" do
        2.times do
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade", {target_version: "17"}.to_json

          expect(last_response.status).to eq(200)
          expect(JSON.parse(last_response.body)).to include("current_version" => "16", "target_version" => "17", "upgrade_status" => "running")
        end
        expect(DB[:audit_log].where(action: "upgrade").count).to eq(1)
      end

      it "does nothing when target_version is the current version" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade", {target_version: "16"}.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("target_version" => "16", "upgrade_status" => "not_running")
        expect(pg.reload.target_version).to eq("16")
      end

      it "refuses a target_version that skips a version" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade", {target_version: "18"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: target_version", {"target_version" => "Database can only be upgraded to the next version, 17"})
        expect(pg.reload.target_version).to eq("16")
      end

      it "logs the upgrade request" do
        expect(Clog).to receive(:emit).with("Postgres database upgrade requested", {postgres_upgrade: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_version: "16",
          target_version: "17",
          read_replica_count: 0,
        }}).and_call_original

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
      end

      it "failed post" do
        old_pg_version = pg.version.to_i
        pg.update(target_storage_size_gib: 256)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(400)
        expect(pg.reload.version.to_i).to eq(old_pg_version)
      end

      it "success get" do
        old_pg_version = pg.version.to_i

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["upgrade_status"]).to eq("running")
        expect(response["current_version"]).to eq(pg.version)
        expect(response["target_version"]).to eq(pg.reload.target_version)
        expect(pg.reload.target_version.to_i).to eq(old_pg_version + 1)
      end

      it "no ongoing upgrade" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(400)
      end

      it "returns the reason an upgrade was blocked" do
        pg.update(target_version: "17")
        message = "Upgrade validation failed."
        details = [{"Setting" => "max_connections", "Expected" => "at least 100"}]
        Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", stack: [{"upgrade_error" => message, "upgrade_error_details" => details}])

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("upgrade_status" => "failed", "upgrade_error" => message, "upgrade_error_details" => details)
      end

      it "retries an eligible failed upgrade without advancing its target version" do
        pg.update(target_version: "17")
        pg.representative_server.strand.update(label: "wait")
        workflow = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("upgrade_status" => "running", "target_version" => "17", "upgrade_error" => nil, "upgrade_retryable" => false)
        expect(workflow.semaphores_dataset.where(name: "retry_upgrade").count).to eq(1)
        expect(pg.reload.target_version).to eq("17")
      end

      it "retries an eligible failed upgrade when target_version names its target" do
        pg.update(target_version: "17")
        pg.representative_server.strand.update(label: "wait")
        workflow = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade", {target_version: "17"}.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("upgrade_status" => "running", "target_version" => "17")
        expect(workflow.semaphores_dataset.where(name: "retry_upgrade").count).to eq(1)
      end

      it "refuses to retry an upgrade failure that requires recovery" do
        pg.update(target_version: "17")
        workflow = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed")

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(400)
        expect(workflow.semaphores_dataset.where(name: "retry_upgrade")).to be_empty
      end
    end

    describe "server" do
      it "returns servers successfully" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/servers"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to be >= 1
        expect(response_body["items"].length).to eq(response_body["count"])

        server = response_body["items"].first
        expect(server).to have_key("id")
        expect(server).to have_key("role")
        expect(server).to have_key("state")
        expect(server).to have_key("synchronization_status")
      end

      it "returns servers during failover" do
        pg.representative_server.strand.update(label: "taking_over")

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/servers"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].first["state"]).to eq("failing_over")
      end
    end

    describe "logs" do
      let(:parseable_client) { instance_double(Parseable::Client) }

      before do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
      end

      def expected_logs_sql(pg_ubid, limit: 51, extra_where: nil)
        cols = '"log_id", "time_unix_nano", "stream", "severity_text", "body", "instance", "server_role", "remote_host_port", "dbname", "pid", "user"'
        condition = extra_where ? "(\"log_id\" IS NOT NULL) AND #{extra_where}" : '"log_id" IS NOT NULL'
        "SELECT #{cols} FROM \"#{pg_ubid}\" WHERE (#{condition}) ORDER BY \"log_id\" DESC LIMIT #{limit}"
      end

      it "returns logs successfully without filters" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(1)
        log = response_body["logs"].first
        expect(log["timestamp"]).to eq("2026-01-01T00:00:00Z")
        expect(log["stream_name"]).to eq("postgres")
        expect(log["severity_level"]).to eq("INFO")
        expect(log["message"]).to eq("started")
        expect(log["server_role"]).to eq("primary")
      end

      it "returns logs successfully with filters" do
        rows = [{"time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(
          expected_logs_sql(pg.ubid, extra_where: "(\"stream\" = 'postgres') AND (\"server_role\" = 'primary') AND (\"severity_text\" = 'INFO') AND (\"message\" LIKE '%SELECT\\_\\%%')"),
          start_time: anything, end_time: anything,
        ).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?stream_name=postgres&server_role=primary&query_pattern=SELECT_%25&severity_level=INFO"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(1)
        log = response_body["logs"].first
        expect(log["timestamp"]).to eq("2026-01-01T00:00:00Z")
        expect(log["stream_name"]).to eq("postgres")
        expect(log["severity_level"]).to eq("INFO")
        expect(log["message"]).to eq("started")
        expect(log["server_role"]).to eq("primary")
      end

      it "includes context when context fields are present" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "connection received", "instance" => pg.representative_server.ubid, "server_role" => "primary", "remote_host_port" => "10.0.0.1:5432", "dbname" => "mydb", "pid" => "1234", "user" => "alice"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log["context"]).to eq("remote_host_port" => "10.0.0.1:5432", "dbname" => "mydb", "pid" => "1234", "user" => "alice")
      end

      it "returns logs with an unclassified severity level" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "UNSPECIFIED", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log["severity_level"]).to eq("UNSPECIFIED")
      end

      it "omits context when no context fields are present" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "pgbouncer", "severity_text" => "INFO", "body" => "listening on 0.0.0.0:5432", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log).not_to have_key("context")
      end

      it "returns pagination_key when more results exist" do
        rows = Array.new(51) { |i| {"log_id" => "0196a9f7-0000-7000-8000-#{i.to_s.rjust(12, "0")}", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "msg", "instance" => "pv05vz1sfkz20qn6ghvv9ermmz", "server_role" => "primary"} }
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(50)
        expect(response_body["pagination_key"]).to eq("0196a9f7-0000-7000-8000-000000000049")
      end

      it "uses pagination_key as a log_id cursor" do
        cursor = "0196a9f7-0000-7000-8000-000000000049"
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid, extra_where: "(\"log_id\" < '#{cursor}')"), start_time: anything, end_time: anything).and_return([])

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?pagination_key=#{cursor}"

        expect(last_response.status).to eq(200)
      end

      it "returns 400 when no parseable client is available" do
        expect(ParseableResource).to receive(:client_for_project).and_return(nil)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response).to have_api_error(400, "Log aggregation is not enabled for this instance")
      end

      it "returns 503 when parseable query fails" do
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_raise(Parseable::Client::Error.new("connection refused"))

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response).to have_api_error(503, "Log service is temporarily unavailable. Please try again in a few moments.")
      end

      it "rejects end time before start time" do
        query_params = {start: (Time.now.utc - 86400).iso8601, end: (Time.now.utc - 2 * 86400).iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"

        expect(last_response).to have_api_error(400, "End time must be after start time")
      end

      it "rejects start time older than 7 days" do
        query_params = {start: (Time.now.utc - 8 * 86400).iso8601, end: (Time.now.utc - 7 * 86400).iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"

        expect(last_response).to have_api_error(400, "Cannot query logs older than 7 days")
      end

      it "rejects time range greater than 24 hours" do
        query_params = {start: (Time.now.utc - 25 * 3600).iso8601, end: Time.now.utc.iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"
        expect(last_response).to have_api_error(400, "Maximum time range for log queries is 24 hours")
      end

      it "rejects limit greater than 500" do
        expect(parseable_client).not_to receive(:query)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?max_log_lines=501"

        expect(last_response).to have_api_error(400, "Maximum limit is 500")
      end

      it "rejects long pattern" do
        expect(parseable_client).not_to receive(:query)

        long_pattern = "foo" * 100

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?query_pattern=#{long_pattern}"
        expect(last_response).to have_api_error(400, "query_pattern must be less than 200 chars")
      end
    end

    describe "backup" do
      it "returns backups successfully" do
        backup = Struct.new(:key, :last_modified)
        backup_time = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [
          backup.new("basebackups_005/backup1_backup_stop_sentinel.json", backup_time - 2 * 24 * 60 * 60),
          backup.new("basebackups_005/backup2_backup_stop_sentinel.json", backup_time - 1 * 24 * 60 * 60),
        ])).at_least(:once)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(2)
        expect(response_body["items"].length).to eq(2)
        expect(response_body["items"][0]["key"]).to eq("basebackups_005/backup1_backup_stop_sentinel.json")
        expect(response_body["items"][1]["key"]).to eq("basebackups_005/backup2_backup_stop_sentinel.json")
      end

      it "returns empty list when no backups exist" do
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [])).at_least(:once)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(0)
        expect(response_body["items"]).to eq([])
      end

      it "returns empty list when blob storage is not configured" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(0)
        expect(response_body["items"]).to eq([])
      end
    end

    describe "backup-credentials" do
      def create_provider_location(provider)
        Location.create(name: "loc-#{provider}", display_name: "#{provider}-loc", ui_name: "#{provider} loc", visible: true, provider:)
      end

      it "returns 400 for read replicas" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-backup-credentials-test",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
        ).subject

        post "/project/#{project.ubid}/location/#{replica.display_location}/postgres/#{replica.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not supported for read replicas. Request credentials on the primary database.")
      end

      it "returns 400 for non-aws databases when the minio flag is not set" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not available for this PostgreSQL database.")
      end

      it "returns 400 for gcp-hosted databases" do
        pg.timeline.update(location_id: create_provider_location("gcp").id)
        project.set_ff_postgres_backup_download_minio(true)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not supported for GCP-hosted PostgreSQL databases.")
      end

      it "returns 400 for aws databases using instance-profile credentials" do
        pg.timeline.update(location_id: create_provider_location("aws").id)
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not available for this PostgreSQL database.")
      end

      it "creates temporary credentials without a CA certificate for aws-hosted databases" do
        aws_location = create_provider_location("aws")
        LocationCredentialAws.create_with_id(aws_location, access_key: "ak", secret_key: "sk")
        pg.timeline.update(location_id: aws_location.id)
        expiration = Time.now.utc + 36 * 60 * 60
        sts_client = Aws::STS::Client.new(stub_responses: true)
        expect(Aws::STS::Client).to receive(:new).and_return(sts_client)
        sts_client.stub_responses(:get_federation_token, credentials: {access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["access_key_id"]).to eq("AKID")
        expect(response_body).not_to have_key("ca_certificate")
      end

      it "returns 400 when the writer policy lacks federation permission (pre-existing timelines)" do
        aws_location = create_provider_location("aws")
        pg.timeline.update(location_id: aws_location.id)
        sts_client = Aws::STS::Client.new(stub_responses: true)
        expect(Aws::STS::Client).to receive(:new).and_return(sts_client)
        sts_client.stub_responses(:get_federation_token, "AccessDenied")

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not yet available for this database. Please contact support if this persists.")
      end

      it "creates temporary credentials for metal-provider databases once the minio flag is set" do
        project.set_ff_postgres_backup_download_minio(true)
        create_minio_cluster_for_blob_storage
        # create_minio_cluster_for_blob_storage seeds the DNS zone under the postgres
        # service project; point MinioCluster#dns_zone's lookup at it so the endpoint resolves.
        allow(Config).to receive(:minio_service_project_id).and_return(Config.postgres_service_project_id)
        expiration = Time.now.utc + 36 * 60 * 60
        minio_client = instance_double(Minio::Client)
        expect(Minio::Client).to receive(:new).and_return(minio_client)
        expect(minio_client).to receive(:assume_role)
          .with(policy: pg.timeline.download_blob_storage_policy, duration_seconds: PostgresTimeline::DOWNLOAD_CREDENTIALS_DURATION_SECONDS)
          .and_return({access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["bucket"]).to eq(pg.timeline.ubid)
        expect(response_body["endpoint"]).to eq("https://walg-minio.minio.test:9000")
        expect(response_body["region"]).to eq("us-east-1")
        expect(response_body["access_key_id"]).to eq("AKID")
        expect(response_body["secret_access_key"]).to eq("SECRET")
        expect(response_body["session_token"]).to eq("TOKEN")
        expect(response_body["expiration"]).to eq(expiration.iso8601)
      end
    end
  end
end

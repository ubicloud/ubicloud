# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres-pool" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }
  let(:pool) { create_postgres_resource_pool(project:, size: 2) }

  def base
    "/project/#{project.ubid}/location/us-east-1/postgres-pool"
  end

  def body
    JSON.parse(last_response.body)
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      [
        [:get, base],
        [:post, base, {size: 1, vm_size: "m8gd.large"}],
        [:get, "#{base}/#{pool.ubid}"],
        [:patch, "#{base}/#{pool.ubid}", {size: 1}],
        [:delete, "#{base}/#{pool.ubid}"],
      ].each do |method, path, params|
        send(method, path, params&.to_json)
        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
      project.set_ff_postgres_warm_pool(true)
      allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
    end

    it "returns 404 without the feature flag" do
      project.set_ff_postgres_warm_pool(false)
      get base
      expect(last_response.status).to eq(404)
      get "#{base}/#{pool.ubid}"
      expect(last_response.status).to eq(404)
    end

    it "lists the pools of the location" do
      other_version = PostgresResourcePool.create(project_id: project.id, location_id: pool.location_id, vm_size: "m8gd.large", version: "16", hostname_version: "v3", size: 1)
      other_size = PostgresResourcePool.create(project_id: project.id, location_id: pool.location_id, vm_size: "m8gd.xlarge", version: "17", hostname_version: "v3", size: 1)
      other_location = create_private_location(project:)
      PostgresResourcePool.create(project_id: project.id, location_id: other_location.id, vm_size: "m8gd.large", version: "17", hostname_version: "v3", size: 1)

      get base
      expect(last_response.status).to eq(200)
      expect(body["count"]).to eq(3)
      expect(body["items"].map { it["id"] }).to contain_exactly(pool.ubid, other_version.ubid, other_size.ubid)
    end

    it "shows a pool with its resource counts" do
      create_pooled_postgres_resource(pool)
      create_pooled_postgres_resource(pool, ready: false)
      create_pooled_postgres_resource(pool).incr_destroy

      get "#{base}/#{pool.ubid}"
      expect(last_response.status).to eq(200)
      expect(body).to eq(
        "id" => pool.ubid, "location" => "us-east-1", "vm_size" => "m8gd.large", "version" => "17", "size" => 2,
        "ready_count" => 1, "provisioning_count" => 1, "created_at" => pool.created_at.iso8601,
      )
    end

    it "returns 404 for a pool of another location or an unknown pool" do
      other = PostgresResourcePool.create(project_id: project.id, location_id: create_private_location(project:).id, vm_size: "m8gd.large", version: "17", hostname_version: "v3", size: 1)
      get "#{base}/#{other.ubid}"
      expect(last_response.status).to eq(404)
      get "#{base}/#{PostgresResourcePool.generate_ubid}"
      expect(last_response.status).to eq(404)
    end

    describe "create" do
      before { LocationAz.create(location_id: Location[name: "us-east-1", project_id: nil].id, az: "a", zone_id: "use1-az6") }

      it "creates a pool with the default version" do
        post base, {size: 3, vm_size: "m8gd.large"}.to_json
        expect(last_response.status).to eq(200)

        pool = PostgresResourcePool[UBID.to_uuid(body["id"])]
        expect(pool.values.slice(:project_id, :vm_size, :version, :size)).to eq(
          project_id: project.id, vm_size: "m8gd.large", version: PostgresResource.default_version, size: 3,
        )
        expect(pool.strand.prog).to eq("Postgres::PostgresResourcePoolNexus")
        expect(body.slice("ready_count", "provisioning_count")).to eq("ready_count" => 0, "provisioning_count" => 0)
        expect(DB[:audit_log].where(action: "create", ubid_type: "pp").count).to eq(1)
      end

      it "creates a pool with a given version" do
        post base, {size: 0, vm_size: "m8gd.large", version: "16"}.to_json
        expect(last_response.status).to eq(200)
        expect(body["version"]).to eq("16")
      end

      it "rejects a second pool for the same size and version" do
        pool
        post base, {size: 1, vm_size: "m8gd.large", version: "17"}.to_json
        expect(last_response.status).to eq(400)
        expect(PostgresResourcePool.count).to eq(1)
      end

      it "rejects a size that cannot be pooled" do
        post base, {size: 1, vm_size: "standard-2"}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_size")
      end

      it "rejects a pool larger than the quota" do
        ProjectQuota.create(project_id: project.id, quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 4)
        post base, {size: 3, vm_size: "m8gd.large"}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
        expect(PostgresResourcePool.count).to eq(0)
      end

      it "fails without valid billing information" do
        allow(Config).to receive(:stripe_secret_key).and_return("secret")
        post base, {size: 1, vm_size: "m8gd.large"}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: billing_info")
      end

      it "fails if the project has hit the spending cutoff" do
        project.update(cutoff_at: Time.now)
        post base, {size: 1, vm_size: "m8gd.large"}.to_json
        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
      end
    end

    describe "update" do
      it "changes the size and wakes the pool strand" do
        pool.strand.update(schedule: Time.now + 3600)
        patch "#{base}/#{pool.ubid}", {size: 5}.to_json
        expect(last_response.status).to eq(200)
        expect(body["size"]).to eq(5)
        expect(pool.reload.size).to eq(5)
        expect(pool.strand.reload.schedule).to be < Time.now
        expect(DB[:audit_log].where(action: "update", ubid_type: "pp").count).to eq(1)
      end

      it "fails if the project has hit the spending cutoff" do
        project.update(cutoff_at: Time.now)
        patch "#{base}/#{pool.ubid}", {size: 5}.to_json
        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(pool.reload.size).to eq(2)
      end

      it "checks quota only for resources the pool does not have yet" do
        create_pooled_postgres_resource(pool)
        ProjectQuota.create(project_id: project.id, quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 4)

        patch "#{base}/#{pool.ubid}", {size: 3}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
        expect(pool.reload.size).to eq(2)

        [2, 0].each do |size|
          patch "#{base}/#{pool.ubid}", {size:}.to_json
          expect(last_response.status).to eq(200)
        end
      end
    end

    it "deletes a pool" do
      delete "#{base}/#{pool.ubid}"
      expect(last_response.status).to eq(204)
      expect(Semaphore.where(strand_id: pool.id, name: "destroy").count).to eq(1)
      expect(DB[:audit_log].where(action: "destroy", ubid_type: "pp").count).to eq(1)
    end

    it "requires the pool permissions" do
      pool
      AccessControlEntry.dataset.destroy
      get base
      expect(JSON.parse(last_response.body)["items"]).to be_empty

      [
        [:post, base, {size: 1, vm_size: "m8gd.large"}],
        [:get, "#{base}/#{pool.ubid}"],
        [:patch, "#{base}/#{pool.ubid}", {size: 1}],
        [:delete, "#{base}/#{pool.ubid}"],
      ].each do |method, path, params|
        send(method, path, params&.to_json)
        expect(last_response.status).to eq(403)
      end
    end
  end
end

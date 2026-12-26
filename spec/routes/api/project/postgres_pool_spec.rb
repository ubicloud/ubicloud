# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "postgres-pool" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }
  let(:pool) { create_postgres_resource_pool(project:, size: 2) }

  it "cannot list without authentication" do
    get "/project/#{project.ubid}/postgres-pool"
    expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
  end

  describe "authenticated" do
    before do
      login_api
      project.set_ff_postgres_warm_pool(true)
      allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
    end

    it "returns 404 without the feature flag" do
      project.set_ff_postgres_warm_pool(false)
      get "/project/#{project.ubid}/postgres-pool"
      expect(last_response.status).to eq(404)
    end

    it "requires the view permission" do
      AccessControlEntry.dataset.destroy
      get "/project/#{project.ubid}/postgres-pool"
      expect(last_response.status).to eq(403)
    end

    it "lists the pools of all locations" do
      other_location = create_private_location(project:)
      other_pool = PostgresResourcePool.create(project_id: project.id, location_id: other_location.id, vm_size: "m8gd.large", version: "17", hostname_version: "v3", size: 1)
      other_project = Project.create(name: "other")
      PostgresResourcePool.create(project_id: other_project.id, location_id: pool.location_id, vm_size: "m8gd.large", version: "17", hostname_version: "v3", size: 1)

      get "/project/#{project.ubid}/postgres-pool"
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["count"]).to eq(2)
      expect(body["items"].map { [it["id"], it["location"]] }).to contain_exactly([pool.ubid, "us-east-1"], [other_pool.ubid, other_location.display_name])
    end
  end
end

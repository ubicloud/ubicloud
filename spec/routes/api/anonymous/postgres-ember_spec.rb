# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "anonymous ember" do
  let(:service_project) { Project.create(name: "ember-service") }
  let(:ember) {
    pg_ember = create_postgres_ember(project_id: service_project.id)
    # Semaphores only insert where a strand with that id already exists.
    Strand.create_with_id(pg_ember, prog: "Ember::Nexus", label: "wait")
    pg_ember
  }

  before do
    allow(Config).to receive(:ember_service_project_id).and_return(service_project.id)
  end

  def authorize(token)
    header "Authorization", "Bearer #{token}"
  end

  it "refuses the whole surface when no service project is configured" do
    allow(Config).to receive(:ember_service_project_id).and_return(nil)
    post "/postgres-ember"
    expect(last_response.status).to eq(501)
  end

  it "answers 404 for anything else on the surface" do
    get "/postgres-ember"
    expect(last_response.status).to eq(404)
  end

  describe "create" do
    it "returns the ember, the token and a claim url" do
      expect(PostgresEmberOperations).to receive(:create) { |**args|
        expect(args[:project_id]).to eq(service_project.id)
        expect(args[:creator_ip]).to eq("127.0.0.1")
        expect(args[:claim_token]).not_to be_nil
        expect(args[:expires_at]).to be > Time.now
        ember
      }
      post "/postgres-ember", {pg_version: "18"}.to_json
      expect(last_response.status).to eq(201)
      body = JSON.parse(last_response.body)
      expect(body["id"]).to eq(ember.ubid)
      expect(body["password"]).to eq(ember.superuser_password)
      expect(body["claim_url"]).to include(body["token"])
    end

    it "offers no claim, and no deadline for one, where the deployment does not let anyone claim" do
      allow(Config).to receive(:postgres_ember_claims).and_return(false)
      expect(PostgresEmberOperations).to receive(:create) { |**args|
        expect(args[:expires_at]).to be_nil
        ember
      }
      post "/postgres-ember"
      body = JSON.parse(last_response.body)
      expect(body["token"]).not_to be_nil
      expect(body).not_to have_key("claim_url")
    end

    it "stops an address that already has as many as it may" do
      allow(Config).to receive(:postgres_ember_anonymous_per_ip).and_return(1)
      ember.update(creator_ip: "127.0.0.1")
      expect(PostgresEmberOperations).not_to receive(:create)
      post "/postgres-ember"
      expect(last_response.status).to eq(429)
      expect(JSON.parse(last_response.body)["error"]["message"])
        .to eq("This address already has 1 embers. Another can be made once one of them is deleted.")
    end

    it "makes room once one of them is deleted" do
      allow(Config).to receive(:postgres_ember_anonymous_per_ip).and_return(1)
      ember.update(creator_ip: "127.0.0.1")
      ember.ember.destroy
      expect(PostgresEmberOperations).to receive(:create).and_return(create_postgres_ember(project_id: service_project.id))
      post "/postgres-ember"
      expect(last_response.status).to eq(201)
    end

    it "says when there is no capacity" do
      expect(PostgresEmberOperations).to receive(:create).and_raise(EmberOperations::NoCapacity.new("no template"))
      post "/postgres-ember"
      expect(last_response.status).to eq(503)
    end
  end

  describe "manage" do
    let(:token) { "token-that-was-handed-out" }

    before do
      ember.update(claim_token_digest: PostgresEmber.hash_claim_token(token))
    end

    it "needs the ember's own token" do
      get "/postgres-ember/#{ember.ubid}"
      expect(last_response.status).to eq(404)

      authorize("wrong")
      get "/postgres-ember/#{ember.ubid}"
      expect(last_response.status).to eq(404)
    end

    it "hides an ember that belongs to somebody's project" do
      ember.ember.update(project_id: Project.create(name: "someone-else").id)
      authorize(token)
      get "/postgres-ember/#{ember.ubid}"
      expect(last_response.status).to eq(404)
    end

    it "hides an ember that does not exist" do
      authorize(token)
      get "/postgres-ember/#{Ember.generate_ubid}"
      expect(last_response.status).to eq(404)
    end

    it "shows the ember with its credentials" do
      authorize(token)
      get "/postgres-ember/#{ember.ubid}"
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["connection_string"]).to include(ember.ubid)
    end

    it "pauses, resumes and resets the password" do
      authorize(token)
      post "/postgres-ember/#{ember.ubid}/pause"
      expect(last_response.status).to eq(200)
      expect(ember.reload.semaphores.map(&:name)).to include("pause")

      expect(EmberOperations).to receive(:resume)
      post "/postgres-ember/#{ember.ubid}/resume"
      expect(last_response.status).to eq(200)

      old = ember.superuser_password
      post "/postgres-ember/#{ember.ubid}/reset-password"
      expect(last_response.status).to eq(200)
      expect(ember.reload.superuser_password).not_to eq(old)
    end

    it "destroys the ember" do
      authorize(token)
      delete "/postgres-ember/#{ember.ubid}"
      expect(last_response.status).to eq(204)
      expect(ember.reload.semaphores.map(&:name)).to include("destroy")
    end
  end
end

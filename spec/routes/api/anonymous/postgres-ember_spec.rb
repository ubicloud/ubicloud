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

  describe "lookup" do
    before { ember.update(host_label: "mydb") }

    def lookup(name, password)
      post "/postgres-ember/lookup", {name:, password:}.to_json
      JSON.parse(last_response.body)
    end

    it "shows a database to whoever has its name and password" do
      allow(Config).to receive(:ember_dormant_ttl_seconds).and_return(600)
      ember.ember.update(state: "paused", last_paused_at: Time.now - 60, expires_at: Time.now + 86400)
      body = lookup(" MyDB ", ember.superuser_password)
      expect(last_response.status).to eq(200)
      expect(body).to include("id" => ember.ubid, "state" => "paused", "host" => "mydb.#{Config.postgres_gateway_hostname_suffix}")
      expect(Time.parse(body["deleted_at"])).to be_within(2).of(Time.now + 540)
      expect(body).not_to have_key("pauses_at")
      expect(body).not_to have_key("stats")
      expect(body).not_to have_key("password")
    end

    it "says when a running database pauses, and what PostgreSQL reports" do
      ember.ember.update(state: "running", last_activity_at: Time.now, idle_timeout_seconds: 60,
        created_at: Time.utc(2026, 11, 12, 9, 0, 0, 125_000), last_started_at: Time.utc(2026, 11, 12, 9, 0, 0, 437_000))
      expect(EmberOperations).to receive(:stats).and_return({"connections" => 1, "database_size_bytes" => 7_654_321})
      body = lookup("mydb", ember.superuser_password)
      expect(Time.parse(body["pauses_at"])).to be_within(2).of(Time.now + 60)
      expect(Time.parse(body["last_started_at"]) - Time.parse(body["created_at"])).to be_within(0.0001).of(0.312)
      expect(body["stats"]).to eq({"connections" => 1, "database_size_bytes" => 7_654_321})
    end

    it "answers a wrong password, an unknown name and a claimed database alike" do
      lookup("mydb", "wrong")
      expect(last_response.status).to eq(404)
      expect(lookup("nobody", ember.superuser_password)["error"]["message"]).to eq("No database with that name and password")
      ember.ember.update(project_id: Project.create(name: "owner").id)
      lookup("mydb", ember.superuser_password)
      expect(last_response.status).to eq(404)
    end
  end

  describe "stats" do
    it "counts the anonymous databases, and the running ones among them" do
      ember.ember.update(state: "running")
      create_postgres_ember(project_id: service_project.id, name: "paused-one", state: "paused")
      create_postgres_ember(name: "someone-elses")
      get "/postgres-ember/stats"
      expect(JSON.parse(last_response.body)).to eq({"databases" => 2, "running" => 1})
      expect(last_response.headers["Cache-Control"]).to eq("public, max-age=30")
    end
  end

  describe "feedback" do
    def send_feedback(**body)
      post "/postgres-ember/feedback", {name: "Ada", email: "ada@example.com", message: "Lovely\n<b>fast</b>"}.merge(body).to_json
      JSON.parse(last_response.body)
    end

    it "keeps it and posts it to the webhook" do
      allow(Config).to receive(:postgres_ember_feedback_webhook_url).and_return("https://hooks.example.com/x")
      expect(Excon).to receive(:post) { |url, body:, **|
        expect(url).to eq("https://hooks.example.com/x")
        expect(JSON.parse(body)["text"]).to eq("*Agentic Postgres feedback* from Ada <mailto:ada@example.com|ada@example.com> (127.0.0.1)\n> Lovely\n> &lt;b&gt;fast&lt;/b&gt;")
      }
      expect(send_feedback).to eq({"thanks" => true})
      expect(last_response.status).to eq(201)
      expect(PostgresEmberFeedback.first.values).to include(name: "Ada", email: "ada@example.com", message: "Lovely\n<b>fast</b>")
    end

    it "keeps it when the webhook fails, or when there is none" do
      allow(Config).to receive(:postgres_ember_feedback_webhook_url).and_return("https://hooks.example.com/x")
      expect(Excon).to receive(:post).and_raise(Excon::Error::Socket.new(StandardError.new("down")))
      allow(Clog).to receive(:emit)
      expect(Clog).to receive(:emit).with("feedback webhook failed", anything)
      send_feedback(name: "", email: "")
      expect(last_response.status).to eq(201)
      allow(Config).to receive(:postgres_ember_feedback_webhook_url).and_return(nil)
      send_feedback
      expect(last_response.status).to eq(201)
      expect(PostgresEmberFeedback.select_order_map(:name)).to contain_exactly(nil, "Ada")
    end

    it "turns away what it cannot use" do
      send_feedback(message: "  ")
      expect(last_response.status).to eq(400)
      expect(send_feedback(email: "not an email")["error"]["message"]).to eq("That email address does not look right")
      send_feedback(message: "x" * 5001)
      expect(last_response.status).to eq(400)
      expect(PostgresEmberFeedback.count).to eq(0)
    end

    it "takes ten an hour from one address" do
      10.times { PostgresEmberFeedback.create(message: "m", ip: "127.0.0.1") }
      send_feedback
      expect(last_response.status).to eq(429)
    end
  end

  describe "recording" do
    it "keeps what each request carried, without its secrets" do
      allow(Clog).to receive(:emit)
      expect(Clog).to receive(:emit).with("anonymous postgres ember request", {anonymous_request: {
        method: "POST", path: "/postgres-ember/lookup", ip: "127.0.0.1", user_agent: "probe/1",
        authorization: true, params: {"name" => "my-app", "password" => "[redacted]", "tags" => ["a"], "extra" => {"token" => "[redacted]", "n" => 1}},
      }})
      header "User-Agent", "probe/1"
      authorize("not-a-token")
      post "/postgres-ember/lookup", {name: "my-app", password: "secret", tags: ["a"], extra: {token: "t", n: 1}}.to_json
      expect(last_response.status).to eq(404)
    end

    it "turns away text that is not UTF-8, rather than failing on it" do
      expect(PostgresEmberOperations).not_to receive(:create)
      post "/postgres-ember", "{\"name\": \"a\xff\"}".b, "CONTENT_TYPE" => "application/json"
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("Text must be valid UTF-8")
    end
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

    it "takes the name and password connecting would give" do
      expect(PostgresEmberOperations).to receive(:create) { |**args|
        expect(args).to include(host_label: "my-app", password: "chosen-secret")
        ember
      }
      post "/postgres-ember", {name: "My-App", password: "chosen-secret"}.to_json
      expect(last_response.status).to eq(201)
    end

    it "turns away a name that is taken, or that could not be one" do
      expect(PostgresEmberOperations).to receive(:create).and_raise(Sequel::UniqueConstraintViolation.new("taken"))
      post "/postgres-ember", {name: "taken"}.to_json
      expect(last_response.status).to eq(409)
      expect(JSON.parse(last_response.body)["error"]["message"]).to eq("That name is already taken. Pick another name.")
      post "/postgres-ember", {name: "not_a_name"}.to_json
      expect(last_response.status).to eq(400)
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

  it "takes an allow list of source networks, normalised" do
    expect(PostgresEmberOperations).to receive(:create) { |**args|
      expect(args[:allowed_cidrs]).to eq(["203.0.113.0/24", "198.51.100.5/32"])
      ember
    }
    post "/postgres-ember", {allowed_cidrs: ["203.0.113.0/24", "198.51.100.5"]}.to_json
    expect(last_response.status).to eq(201)
  end

  it "rejects an invalid CIDR in the allow list" do
    expect(PostgresEmberOperations).not_to receive(:create)
    post "/postgres-ember", {allowed_cidrs: ["nonsense"]}.to_json
    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body).dig("error", "message")).to include("not a valid CIDR")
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

    it "sets and clears the source allow list" do
      authorize(token)
      post "/postgres-ember/#{ember.ubid}/allowed-cidrs", {allowed_cidrs: ["203.0.113.0/24"]}.to_json
      expect(last_response.status).to eq(200)
      expect(ember.reload.allowed_cidrs.map(&:to_s)).to eq(["203.0.113.0/24"])

      post "/postgres-ember/#{ember.ubid}/allowed-cidrs", {allowed_cidrs: []}.to_json
      expect(last_response.status).to eq(200)
      expect(ember.reload.allowed_cidrs).to be_nil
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

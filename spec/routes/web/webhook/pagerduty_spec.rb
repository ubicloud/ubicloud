# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "pagerduty" do
  let(:pg) { Page.create(tag: "dummy-tag", created_at: Time.utc(2026, 12, 1)) }
  let(:incident_key) { Page.client.deduplication_key(pg.tag) }

  before { pg }

  it "returns 404 without a configured webhook secret" do
    send_webhook

    expect(page.status_code).to eq(404)
    expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
  end

  context "with a webhook secret" do
    before do
      expect(Config).to receive(:pagerduty_webhook_secret).and_return("secret").at_least(:once)
    end

    it "returns 401 without a signature header" do
      page.driver.post("/webhook/pagerduty", "{}")

      expect(page.status_code).to eq(401)
      expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
    end

    it "returns 401 with an invalid signature" do
      send_webhook(secret: "wrong")

      expect(page.status_code).to eq(401)
      expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
    end

    it "accepts a request with one valid signature among several" do
      send_webhook(extra_signature: "v1=#{"0" * 64}")

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 10), acknowledged_by: "Alice Smith")
    end

    it "records the acknowledgement time and agent" do
      send_webhook

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 10), acknowledged_by: "Alice Smith")
    end

    it "records an acknowledgement without an agent" do
      send_webhook(agent: nil)

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 10), acknowledged_by: nil)
    end

    it "lets the latest acknowledgement win" do
      send_webhook
      send_webhook(occurred_at: "2026-12-15T11:00:00.000Z", agent: {id: "agent-id", type: "user_reference", summary: "Bob Jones"})

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 11), acknowledged_by: "Bob Jones")
    end

    it "clears the acknowledgement when the incident is triggered again" do
      send_webhook
      send_webhook(event_type: "incident.unacknowledged", agent: nil, occurred_at: "2026-12-15T11:00:00.000Z", data: {id: "incident-id", type: "incident", status: "triggered", incident_key:})

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
    end

    it "ignores other incident events" do
      send_webhook
      send_webhook(event_type: "incident.priority_updated", agent: {id: "agent-id", type: "user_reference", summary: "Carol"}, data: {id: "incident-id", type: "incident", status: "acknowledged", incident_key:})

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 10), acknowledged_by: "Alice Smith")
    end

    it "ignores incidents that do not match an active page" do
      send_webhook(data: {id: "incident-id", type: "incident", status: "acknowledged", incident_key: "unknown"})

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
    end

    it "does not acknowledge a resolved page that shares the active page's tag" do
      resolved = Page.create(tag: pg.tag, created_at: Time.utc(2026, 11, 1), resolved_at: Time.utc(2026, 11, 2), acknowledged_at: Time.utc(2026, 11, 1, 12), acknowledged_by: "Old Responder")
      send_webhook

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 12, 15, 10), acknowledged_by: "Alice Smith")
      expect(resolved.refresh).to have_attributes(acknowledged_at: Time.utc(2026, 11, 1, 12), acknowledged_by: "Old Responder")
    end

    it "does not acknowledge a page created after the event" do
      send_webhook(occurred_at: "2026-11-30T10:00:00.000Z")

      expect(page.status_code).to eq(204)
      expect(pg.refresh).to have_attributes(acknowledged_at: nil, acknowledged_by: nil)
    end
  end

  def send_webhook(secret: "secret", extra_signature: nil, **event)
    body = {
      event: {
        id: "event-id",
        event_type: "incident.acknowledged",
        resource_type: "incident",
        occurred_at: "2026-12-15T10:00:00.000Z",
        agent: {id: "agent-id", type: "user_reference", summary: "Alice Smith"},
        data: {id: "incident-id", type: "incident", status: "acknowledged", incident_key:},
      }.merge(event),
    }.to_json

    signature = "v1=#{OpenSSL::HMAC.hexdigest("SHA256", secret, body)}"
    page.driver.post("/webhook/pagerduty", body, {
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_PAGERDUTY_SIGNATURE" => [extra_signature, signature].compact.join(","),
    })
  end
end

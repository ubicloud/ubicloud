# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresEmberFeedback do
  it "counts an address's messages from the last hour" do
    2.times { described_class.create(message: "m", ip: "203.0.113.9") }
    described_class.create(message: "m", ip: "203.0.113.9", created_at: Time.now - 7200)
    described_class.create(message: "m", ip: "198.51.100.1")
    expect(described_class.recent_count_for("203.0.113.9")).to eq(2)
  end
end

# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresEmberBan do
  it "bans an address until the ban expires" do
    expect(Clog).to receive(:emit).with("postgres ember ban", hash_including(:postgres_ember_ban))
    described_class.ban("203.0.113.9", hours: 1, reason: "probing")
    expect(described_class.banned?("203.0.113.9")).to be true
    expect(described_class.banned?("203.0.113.10")).to be false
    described_class.first.update(expires_at: Time.now - 1)
    expect(described_class.banned?("203.0.113.9")).to be false
  end

  it "bans every address in a network" do
    described_class.ban("2001:db8:1:2::/64", hours: 1)
    expect(described_class.banned?("2001:db8:1:2::77")).to be true
    expect(described_class.banned?("2001:db8:1:3::77")).to be false
  end

  it "extends a ban made again, and lifts one" do
    described_class.ban("203.0.113.9", hours: 1)
    described_class.ban("203.0.113.9", hours: 48, reason: "again")
    expect(described_class.count).to eq(1)
    expect(described_class.first).to have_attributes(reason: "again", expires_at: be > Time.now + 47 * 60 * 60)
    expect(described_class.lift("203.0.113.9")).to eq(1)
    expect(described_class.banned?("203.0.113.9")).to be false
  end
end

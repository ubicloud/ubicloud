# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli pg upgrade" do
  before do
    expect(Config).to receive(:postgres_service_project_id).and_return(@project.id).at_least(:once)
    cli(%w[pg eu-central-h1/test-pg create -s standard-2 -S 64 -v 16])
    @pg = PostgresResource.first
    @ref = [@pg.display_location, @pg.name].join("/")
  end

  it "schedules upgrade from version 16 to 17" do
    expect(@pg.target_version).to eq "16"
    allow(@pg).to receive(:needs_convergence?).and_return(false)

    expect(cli(%W[pg #{@ref} upgrade])).to eq "Scheduled major version upgrade of PostgreSQL database with id #{@pg.ubid} to version 17.\n"

    @pg.reload
    expect(@pg.target_version).to eq "17"
  end

  it "schedules upgrade from version 16 directly to 18" do
    expect(cli(%W[pg #{@ref} upgrade -v 18])).to eq "Scheduled major version upgrade of PostgreSQL database with id #{@pg.ubid} to version 18.\n"
    expect(@pg.reload.target_version).to eq "18"
  end

  it "fails to upgrade to a version that is not later than the current one" do
    @pg.representative_server.update(version: "18")
    @pg.update(target_version: "18")

    expect(cli(%W[pg #{@ref} upgrade -v 17], status: 400)).to eq "! Unexpected response status: 400\nDetails: Validation failed for following fields: target_version\n  target_version: Cannot upgrade to version 17. Available versions: 19\n"
  end

  it "fails to upgrade when database cannot be upgraded" do
    @pg.representative_server.update(version: PostgresResource::LATEST_VERSION)
    @pg.update(target_version: PostgresResource::LATEST_VERSION)

    expect(cli(%W[pg #{@ref} upgrade], status: 400)).to include("Database is already at the latest version")
  end
end

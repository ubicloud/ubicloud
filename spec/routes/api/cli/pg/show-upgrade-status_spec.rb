# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli pg show-upgrade-status" do
  before do
    expect(Config).to receive(:postgres_service_project_id).and_return(@project.id).at_least(:once)
    @pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: @project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "test-pg",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
      target_version: 16,
    ).subject
    @ref = [@pg.display_location, @pg.name].join("/")
  end

  it "raises error when database is not upgrading" do
    expect(cli(%W[pg #{@ref} show-upgrade-status], status: 400)).to include("Database is not upgrading")
  end

  it "shows upgrade status when database needs upgrade" do
    @pg.update(target_version: 17)
    Strand.create(parent_id: @pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "start")

    output = cli(%W[pg #{@ref} show-upgrade-status])
    expect(output).to include("Major version upgrade of PostgreSQL database #{@pg.ubid} to version 17")
    expect(output).to include("Status: running")
    expect(output).to include("Stage: start")
  end

  it "shows upgrade status when upgrade failed" do
    @pg.update(target_version: 17)
    Strand.create(parent_id: @pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed")

    expect(cli(%W[pg #{@ref} show-upgrade-status])).to eq <<~OUTPUT
      Major version upgrade of PostgreSQL database #{@pg.ubid} to version 17
      Status: failed
      Stage: upgrade_failed

      To find the cause of the failure, see the upgrade logs:
        ubi pg #{@ref} get-logs --stream-name upgrade -l 500
      To stay on the current version, or to start again after you fix the cause, cancel the upgrade:
        ubi pg #{@ref} cancel-upgrade
    OUTPUT
  end

  it "shows the upgrade logs command for the time of the failure" do
    failed_at = Time.now.utc.floor - 2 * 60 * 60
    @pg.update(target_version: 17)
    Strand.create(parent_id: @pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", stack: [{"upgrade_failed_at" => failed_at.strftime("%F %T.%6N %z")}])

    expect(cli(%W[pg #{@ref} show-upgrade-status])).to eq <<~OUTPUT
      Major version upgrade of PostgreSQL database #{@pg.ubid} to version 17
      Status: failed
      Stage: upgrade_failed

      To find the cause of the failure, see the upgrade logs:
        ubi pg #{@ref} get-logs --stream-name upgrade -l 500 --start #{(failed_at - 60 * 60).iso8601} --end #{(failed_at + 60).iso8601}
      To stay on the current version, or to start again after you fix the cause, cancel the upgrade:
        ubi pg #{@ref} cancel-upgrade
    OUTPUT
  end

  it "leaves out the upgrade logs command once the logs are too old to query" do
    failed_at = Time.now.utc.floor - Option::POSTGRES_LOG_MAX_AGE - 60 * 60
    @pg.update(target_version: 17)
    Strand.create(parent_id: @pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", stack: [{"upgrade_failed_at" => failed_at.strftime("%F %T.%6N %z")}])

    expect(cli(%W[pg #{@ref} show-upgrade-status])).to eq <<~OUTPUT
      Major version upgrade of PostgreSQL database #{@pg.ubid} to version 17
      Status: failed
      Stage: upgrade_failed

      To stay on the current version, or to start again after you fix the cause, cancel the upgrade:
        ubi pg #{@ref} cancel-upgrade
    OUTPUT
  end

  it "shows upgrade stage N/A when strand unavailable" do
    @pg.update(target_version: 17)

    output = cli(%W[pg #{@ref} show-upgrade-status])
    expect(output).to include("Major version upgrade of PostgreSQL database #{@pg.ubid} to version 17")
    expect(output).to include("Status: running")
    expect(output).to include("Stage: N/A")
  end

  it "shows the reason an upgrade was blocked" do
    @pg.update(target_version: 17)
    message = "Upgrade validation failed."
    Strand.create(parent_id: @pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
      stack: [{"upgrade_error" => message, "upgrade_error_details" => [{"Setting" => "max_connections", "Expected" => "at least 100"}]}])

    output = cli(%W[pg #{@ref} show-upgrade-status])
    expect(output).to include("Status: failed", "Error: #{message}")
    expect(output).to include("Setting: max_connections", "Expected: at least 100")
  end
end

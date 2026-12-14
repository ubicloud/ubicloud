# frozen_string_literal: true

require_relative "../lib/postgres_upgrade"
require "tmpdir"

RSpec.describe PostgresUpgrade do
  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:postgres_upgrade) { described_class.new("17", "16", logger) }

  before do
    # Mock the util methods from common/lib/util
    stub_const("EXTENSION_UPGRADE_SCRIPTS", {
      17 => {
        "postgis" => "SELECT postgis_extensions_upgrade();",
      },
    })
  end

  describe "#initialize" do
    it "converts the target and source versions to integers" do
      upgrade = described_class.new("17", "16", logger)
      expect(upgrade.instance_variable_get(:@version)).to eq(17)
      expect(upgrade.instance_variable_get(:@prev_version)).to eq(16)
    end

    it "accepts a source more than one major version older" do
      upgrade = described_class.new("18", "16", logger)
      expect(upgrade.instance_variable_get(:@version)).to eq(18)
      expect(upgrade.instance_variable_get(:@prev_version)).to eq(16)
    end
  end

  describe "#create_upgrade_dir" do
    it "creates upgrade directory with correct permissions" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "mkdir", "-p", "/dat/upgrade/17")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "chown", "postgres:postgres", "/dat/upgrade/17")
      postgres_upgrade.create_upgrade_dir
    end
  end

  describe "#disable_archiving" do
    it "disables archiving without reload by default" do
      expect(postgres_upgrade).to receive(:_run_command).with("echo 'archive_mode = on\narchive_command = false' | sudo tee /etc/postgresql/17/main/conf.d/100-upgrade.conf")
      expect(postgres_upgrade).not_to receive(:_run_command).with("sudo", "pg_ctlcluster", "17", "main", "reload")
      postgres_upgrade.disable_archiving(17)
    end

    it "disables archiving and reloads when reload: true" do
      expect(postgres_upgrade).to receive(:_run_command).with("echo 'archive_mode = on\narchive_command = false' | sudo tee /etc/postgresql/16/main/conf.d/100-upgrade.conf")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "pg_ctlcluster", "16", "main", "reload")
      postgres_upgrade.disable_archiving(16, reload: true)
    end
  end

  describe ".promote" do
    it "promotes server using pg_promote" do
      expect(described_class).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT pg_catalog.pg_is_in_recovery();' 2>/dev/null || echo 't'").and_return("t\n")
      expect(described_class).to receive(:_run_command).with("sudo -u postgres psql -t -c \"SELECT pg_promote(true, 300)\"").and_return("t\n")
      described_class.promote(logger)
    end

    it "fails when pg_promote returns false" do
      expect(described_class).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT pg_catalog.pg_is_in_recovery();' 2>/dev/null || echo 't'").and_return("t\n")
      expect(described_class).to receive(:_run_command).with("sudo -u postgres psql -t -c \"SELECT pg_promote(true, 300)\"").and_return("f\n")
      expect { described_class.promote(logger) }.to raise_error(RuntimeError, /pg_promote returned "f"/)
    end

    it "skips promotion if server is already promoted" do
      expect(described_class).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT pg_catalog.pg_is_in_recovery();' 2>/dev/null || echo 't'").and_return("f\n")
      expect(described_class).not_to receive(:_run_command).with("sudo -u postgres psql -t -c \"SELECT pg_promote(true, 300)\"")
      expect(logger).to receive(:info).with("Server is already promoted (not in recovery mode)")
      described_class.promote(logger)
    end
  end

  describe "#remove_walg_credentials" do
    it "stops wal-g daemon and removes credentials file" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo systemctl stop wal-g", expect: [0, 1, 4, 5])
      expect(postgres_upgrade).to receive(:_run_command).with("sudo rm -f /etc/postgresql/wal-g.env")
      postgres_upgrade.remove_walg_credentials
    end
  end

  describe "#disable_previous_version" do
    it "disables and stops previous version service and its io-throttle timer" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "postgresql@16-main")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "io-throttle@16-main.timer")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "disk-full-check@17.timer")
      postgres_upgrade.disable_previous_version
    end
  end

  describe "#initialize_new_version" do
    it "sets up new postgres version" do
      pg_setup = instance_double(PostgresSetup)
      expect(PostgresSetup).to receive(:new).with(17).and_return(pg_setup)
      expect(pg_setup).to receive(:install_packages)
      expect(pg_setup).to receive(:setup_data_directory)
      expect(pg_setup).to receive(:create_cluster)
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "postgresql@16-main")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "io-throttle@16-main.timer")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "disable", "--now", "disk-full-check@17.timer")
      postgres_upgrade.initialize_new_version
    end
  end

  describe "#apply_user_config" do
    it "writes user config to 099-user.conf" do
      expect(postgres_upgrade).to receive(:safe_write_to_file).with("/etc/postgresql/17/main/conf.d/099-user.conf", "wal_level = 'logical'\nmax_replication_slots = '20'")
      postgres_upgrade.apply_user_config({"wal_level" => "logical", "max_replication_slots" => "20"})
    end

    it "writes an empty file when user config is empty" do
      expect(postgres_upgrade).to receive(:safe_write_to_file).with("/etc/postgresql/17/main/conf.d/099-user.conf", "")
      postgres_upgrade.apply_user_config({})
    end
  end

  describe "#run_check" do
    it "runs pg_upgrade with --check option" do
      expect(postgres_upgrade).to receive(:run_pg_upgrade_cmd).with("--check")
      postgres_upgrade.run_check
    end
  end

  describe "#run_pg_upgrade" do
    it "runs pg_upgrade with --link option" do
      expect(postgres_upgrade).to receive(:run_pg_upgrade_cmd).with("--link")
      postgres_upgrade.run_pg_upgrade
    end
  end

  describe "#enable_new_version" do
    it "enables and starts new version service" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "enable", "--now", "postgresql@17-main")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "systemctl", "enable", "--now", "disk-full-check@17.timer")
      postgres_upgrade.enable_new_version
    end
  end

  describe "#wait_for_postgres_to_start" do
    it "waits for postgres to become ready" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres pg_isready").and_raise(StandardError).once
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres pg_isready").and_return("")
      expect(postgres_upgrade).to receive(:sleep).with(1)

      postgres_upgrade.wait_for_postgres_to_start
    end

    it "raises when postgres fails to start before deadline" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres pg_isready").and_raise(StandardError)
      expect(Time).to receive(:now).and_return(Time.at(0), Time.at(61))
      expect { postgres_upgrade.wait_for_postgres_to_start }.to raise_error("Postgres failed to start")
    end
  end

  describe "#run_post_upgrade_scripts" do
    it "executes all SQL scripts in upgrade directory" do
      expect(Dir).to receive(:glob).with("/dat/upgrade/17/*.sql").and_yield("/dat/upgrade/17/script1.sql").and_yield("/dat/upgrade/17/script2.sql")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-f", "/dat/upgrade/17/script1.sql")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-f", "/dat/upgrade/17/script2.sql")
      postgres_upgrade.run_post_upgrade_scripts
    end
  end

  describe "#run_post_upgrade_extension_update" do
    it "updates extensions on databases where they are installed" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false;'").and_return("postgres\nmydb\n")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'postgis'").and_return("1")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "mydb", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'postgis'").and_return("")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", stdin: "SELECT postgis_extensions_upgrade();")
      expect(logger).to receive(:info).with("Running post upgrade extension update for postgis")
      expect(logger).to receive(:info).with("Running post upgrade extension update for postgis on database postgres")

      postgres_upgrade.run_post_upgrade_extension_update
    end

    it "skips databases where extension is not installed" do
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false;'").and_return("postgres\n")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'postgis'").and_return("")
      expect(postgres_upgrade).not_to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", stdin: anything)
      expect(logger).to receive(:info).with("Running post upgrade extension update for postgis")

      postgres_upgrade.run_post_upgrade_extension_update
    end

    it "escapes dangerous database and extension names correctly" do
      stub_const("EXTENSION_UPGRADE_SCRIPTS", {
        17 => {
          "ext'sname" => "ALTER EXTENSION \"ext'sname\" UPDATE;",
        },
      })
      expect(postgres_upgrade).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false;'").and_return("mydb$(pwd)\n")
      expect(logger).to receive(:info).with("Running post upgrade extension update for ext'sname")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "mydb$(pwd)", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'ext''sname'").and_return("1")
      expect(postgres_upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "mydb$(pwd)", "-v", "ON_ERROR_STOP=1", stdin: "ALTER EXTENSION \"ext'sname\" UPDATE;")
      expect(logger).to receive(:info).with("Running post upgrade extension update for ext'sname on database mydb$(pwd)")

      postgres_upgrade.run_post_upgrade_extension_update
    end

    it "runs each script once across all skipped versions" do
      stub_const("EXTENSION_UPGRADE_SCRIPTS", {
        17 => {"postgis" => "SELECT postgis_extensions_upgrade();", "ext17" => "SELECT 17;"},
        19 => {"postgis" => "SELECT postgis_extensions_upgrade();"},
      })
      upgrade = described_class.new("19", "16", logger)
      expect(upgrade).to receive(:_run_command).with("sudo -u postgres psql -t -c 'SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false;'").and_return("postgres\n")
      expect(upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'postgis'").and_return("1")
      expect(upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", stdin: "SELECT postgis_extensions_upgrade();").once
      expect(upgrade).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'ext17'").and_return("")

      upgrade.run_post_upgrade_extension_update
    end
  end

  describe "#run_pg_upgrade_cmd" do
    it "changes directory and runs pg_upgrade command" do
      expect(Dir).to receive(:chdir).with("/dat/upgrade/17").and_yield
      expect(postgres_upgrade).to receive(:pg_upgrade_cmdline).with("--check").and_return(["pg_upgrade_command"])
      expect(postgres_upgrade).to receive(:_run_command).with("pg_upgrade_command")

      postgres_upgrade.run_pg_upgrade_cmd("--check")
    end
  end

  describe "#pg_upgrade_cmdline" do
    it "constructs correct pg_upgrade command" do
      expected_cmd = ["sudo", "-u", "postgres", "/usr/lib/postgresql/17/bin/pg_upgrade",
        "--old-bindir", "/usr/lib/postgresql/16/bin",
        "--old-datadir", "/etc/postgresql/16/main/",
        "--new-bindir", "/usr/lib/postgresql/17/bin",
        "--new-datadir", "/etc/postgresql/17/main/",
        "--check"]
      expect(postgres_upgrade.pg_upgrade_cmdline("--check")).to eq(expected_cmd)
    end

    it "uses the binaries and data of the given previous version" do
      expected_cmd = ["sudo", "-u", "postgres", "/usr/lib/postgresql/18/bin/pg_upgrade",
        "--old-bindir", "/usr/lib/postgresql/16/bin",
        "--old-datadir", "/etc/postgresql/16/main/",
        "--new-bindir", "/usr/lib/postgresql/18/bin",
        "--new-datadir", "/etc/postgresql/18/main/",
        "--link"]
      expect(described_class.new("18", "16", logger).pg_upgrade_cmdline("--link")).to eq(expected_cmd)
    end
  end

  describe "#upgrade" do
    it "executes complete upgrade workflow in correct order" do
      user_config = {"wal_level" => "logical"}
      expect(postgres_upgrade).to receive(:rm_if_exists).with("/dat/upgrade/17/failure.json").ordered
      expect(postgres_upgrade).to receive(:create_upgrade_dir).ordered
      expect(postgres_upgrade).to receive(:remove_walg_credentials).ordered
      expect(postgres_upgrade).to receive(:disable_archiving).with(16, reload: true).ordered
      expect(postgres_upgrade).to receive(:wait_for_postgres_to_start).ordered
      expect(described_class).to receive(:promote).with(logger).ordered
      expect(postgres_upgrade).to receive(:initialize_new_version).ordered
      expect(postgres_upgrade).to receive(:apply_user_config).with(user_config).ordered
      expect(postgres_upgrade).to receive(:run_check).ordered
      expect(postgres_upgrade).to receive(:run_pg_upgrade).ordered
      expect(postgres_upgrade).to receive(:disable_archiving).with(17).ordered
      expect(postgres_upgrade).to receive(:enable_new_version).ordered
      expect(postgres_upgrade).to receive(:wait_for_postgres_to_start).ordered
      expect(postgres_upgrade).to receive(:run_post_upgrade_scripts).ordered
      expect(postgres_upgrade).to receive(:run_post_upgrade_extension_update).ordered
      postgres_upgrade.upgrade({"user_config" => user_config})
    end

    it "writes a failure report and raises again when a step fails" do
      error = RuntimeError.new("Postgres failed to start")
      expect(postgres_upgrade).to receive(:rm_if_exists).with("/dat/upgrade/17/failure.json")
      expect(postgres_upgrade).to receive(:create_upgrade_dir)
      expect(postgres_upgrade).to receive(:remove_walg_credentials).and_raise(error)
      expect(postgres_upgrade).to receive(:write_failure).with(error)

      expect { postgres_upgrade.upgrade({"user_config" => {}}) }.to raise_error(error)
    end
  end

  describe "#write_failure" do
    let(:report_path) { "/dat/upgrade/17/failure.json" }

    before { postgres_upgrade.log_step("Running check") }

    it "reports a failed check with its problem objects, up to a limit" do
      Dir.mktmpdir do |dir|
        libraries = File.join(dir, "loadable_libraries.txt")
        File.write(libraries, (1..12).map { |i| "could not load library \"$libdir/lib#{i}\"" }.join("\n") + "\n\n")
        stdout = <<~OUTPUT
          Checking for presence of required libraries                 fatal

          Your installation references loadable libraries that are missing from the
          new installation.  You can add these libraries to the new installation,
          or remove the functions using them from the old installation.  A list of
          problem libraries is in the file:
              #{libraries}
          Failure, exiting
        OUTPUT
        problems = (1..10).map { |i| "could not load library \"$libdir/lib#{i}\"" } + ["2 more in the upgrade logs"]
        expect(logger).to receive(:info).with(/\AChecking for presence of required libraries: could not load library/).exactly(12).times
        expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
          "step" => "Running check",
          "details" => [{"Check" => "Checking for presence of required libraries", "Problems" => problems.join("; ")}],
        }))

        postgres_upgrade.write_failure(CommandFail.new("command failed: pg_upgrade --check", stdout, ""))
      end
    end

    it "matches each failed data type check of pg_upgrade 17 and later to its problem file" do
      Dir.mktmpdir do |dir|
        reg_types = File.join(dir, "tables_using_reg.txt")
        File.write(reg_types, "In database: app\n  public.jobs.handler\n")
        aclitem = File.join(dir, "tables_using_aclitem.txt")
        File.write(aclitem, "In database: app\n  public.grants.acl\n")
        stdout = <<~OUTPUT
          Checking data type usage                                    failed check: Checking for reg* data types in user tables
          failed check: Checking for incompatible "aclitem" data type

          Data type checks failed: 
          Your installation contains one of the reg* data types in user tables.
          These data types reference system OIDs that are not preserved by
          pg_upgrade, so this cluster cannot currently be upgraded.  You can
          drop the problem columns and restart the upgrade.
          A list of the problem columns is in the file:
              #{reg_types}

          Your installation contains the "aclitem" data type in user tables.
          The internal format of "aclitem" changed in PostgreSQL version 16
          so this cluster cannot currently be upgraded.  You can drop the
          problem columns and restart the upgrade.
          A list of the problem columns is in the file:
              #{aclitem}
          Failure, exiting
        OUTPUT
        expect(logger).to receive(:info).with(/\AChecking for reg\* data types in user tables: /).twice
        expect(logger).to receive(:info).with(/\AChecking for incompatible "aclitem" data type: /).twice
        expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
          "step" => "Running check",
          "details" => [
            {"Check" => "Checking for reg* data types in user tables", "Problems" => "In database: app; public.jobs.handler"},
            {"Check" => "Checking for incompatible \"aclitem\" data type", "Problems" => "In database: app; public.grants.acl"},
          ],
        }))

        postgres_upgrade.write_failure(CommandFail.new("command failed: pg_upgrade --check", stdout, ""))
      end
    end

    it "replaces bytes that are not valid UTF-8 in problem objects" do
      Dir.mktmpdir do |dir|
        reg_types = File.join(dir, "tables_using_reg.txt")
        File.binwrite(reg_types, "In database: caf\xE9\n  public.caf\xC3\xA9.handler\n")
        stdout = <<~OUTPUT
          Checking data type usage                                    failed check: Checking for reg* data types in user tables

          Data type checks failed: 
          A list of the problem columns is in the file:
              #{reg_types}
        OUTPUT
        expect(logger).to receive(:info).with("Checking for reg* data types in user tables: In database: caf\uFFFD")
        expect(logger).to receive(:info).with("Checking for reg* data types in user tables: public.caf\u00E9.handler")
        expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
          "step" => "Running check",
          "details" => [{"Check" => "Checking for reg* data types in user tables", "Problems" => "In database: caf\uFFFD; public.caf\u00E9.handler"}],
        }))

        postgres_upgrade.write_failure(CommandFail.new("command failed: pg_upgrade --check", stdout, ""))
      end
    end

    it "leaves out the check name when a problem file has no check before it" do
      Dir.mktmpdir do |dir|
        reg_types = File.join(dir, "tables_using_reg.txt")
        File.write(reg_types, "public.jobs.handler\n")
        expect(logger).to receive(:info).with("public.jobs.handler")
        expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
          "step" => "Running check",
          "details" => [{"Problems" => "public.jobs.handler"}],
        }))

        postgres_upgrade.write_failure(CommandFail.new("command failed: pg_upgrade --check", "    #{reg_types}\n", ""))
      end
    end

    it "reports the error when pg_upgrade lists no problem files" do
      expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
        "step" => "Running check",
        "details" => [{"Error" => "command failed: pg_upgrade --check"}],
      }))

      postgres_upgrade.write_failure(CommandFail.new("command failed: pg_upgrade --check", "Failure, exiting\n", ""))
    end

    it "reports the error of a failure that has no command output" do
      expect(postgres_upgrade).to receive(:safe_write_to_file).with(report_path, JSON.generate({
        "step" => "Running check",
        "details" => [{"Error" => "Postgres failed to start"}],
      }))

      postgres_upgrade.write_failure(RuntimeError.new("Postgres failed to start"))
    end

    it "logs a warning when the report cannot be written" do
      expect(postgres_upgrade).to receive(:safe_write_to_file).and_raise(Errno::ENOENT, report_path)
      expect(logger).to receive(:warn).with("Could not write the upgrade failure report: No such file or directory - #{report_path}")

      postgres_upgrade.write_failure(RuntimeError.new("Postgres failed to start"))
    end
  end
end

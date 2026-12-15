# frozen_string_literal: true

require_relative "../lib/standby_backup"

RSpec.describe StandbyBackup do
  let(:psql) { ["sudo", "-u", "postgres", "psql", "-XAt", "-c"] }
  let(:conninfo) { "postgres://ubi_replication@pg.private.example?sslcert=/etc/ssl/certs/client.crt&dbname=postgres" }

  def expect_primary(sql)
    expect(described_class).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-XAt", "-d", conninfo, "-c", sql).ordered
  end

  describe ".run" do
    let(:backup_push) { ["sudo", "-u", "postgres", "wal-g", "backup-push", "/dat/18/data", "--config", "/etc/postgresql/wal-g.env", "--verify", "--wait-for-archive"] }

    def expect_in_recovery(answer)
      expect(described_class).to receive(:_run_command).with(*psql, "SELECT pg_catalog.pg_is_in_recovery()").and_return("#{answer}\n").ordered
    end

    def expect_start_prepared
      expect(described_class).to receive(:_run_command).with(*psql, "SELECT setting FROM pg_catalog.pg_settings WHERE name = 'primary_conninfo'").and_return("#{conninfo}\n").ordered
      expect(described_class).to receive(:switch_wal_and_checkpoint_primary).with(conninfo).ordered
      expect(described_class).to receive(:wait_for_primary_checkpoint_replayed).with(conninfo).ordered
      expect(described_class).to receive(:_run_command).with(*psql, "CHECKPOINT").ordered
    end

    it "prepares the start and pushes the backup under the CPU weight" do
      expect_in_recovery("t")
      expect_start_prepared
      expect(described_class).to receive(:_run_command).with("systemd-run", "--scope", "--collect", "-p", "CPUWeight=25", *backup_push).ordered

      described_class.run("18", "25")
    end

    it "pushes the backup in an idle scope" do
      expect_in_recovery("t")
      expect_start_prepared
      expect(described_class).to receive(:_run_command).with("systemd-run", "--scope", "--collect", "-p", "CPUWeight=idle", *backup_push).ordered

      described_class.run("18", "idle")
    end

    it "pushes the backup without a scope when no usable CPU weight is given" do
      [[], ["0"]].each do |weight|
        expect_in_recovery("t")
        expect_start_prepared
        expect(described_class).to receive(:_run_command).with(*backup_push).ordered

        described_class.run("18", *weight)
      end
    end

    it "fails when backup-push fails" do
      expect_in_recovery("t")
      expect_start_prepared
      expect(described_class).to receive(:_run_command).with(*backup_push).and_raise(CommandFail.new("command failed: wal-g", "", "ERROR: upload failed")).ordered

      expect { described_class.run("18") }.to raise_error(CommandFail)
    end

    it "refuses to back up a server that is no longer a standby" do
      expect_in_recovery("f")
      expect(described_class).not_to receive(:switch_wal_and_checkpoint_primary)

      expect { described_class.run("18", "25") }.to raise_error(RuntimeError, "Not in recovery; a primary backs up with take-backup")
    end
  end

  describe ".standby?" do
    it "is true when the server is in recovery" do
      expect(described_class).to receive(:_run_command).with(*psql, "SELECT pg_catalog.pg_is_in_recovery()").and_return("t\n")
      expect(described_class.standby?).to be(true)
    end

    it "is false on a primary" do
      expect(described_class).to receive(:_run_command).with(*psql, "SELECT pg_catalog.pg_is_in_recovery()").and_return("f\n")
      expect(described_class.standby?).to be(false)
    end
  end

  describe ".switch_wal_and_checkpoint_primary" do
    it "switches WAL on the primary before checkpointing it" do
      expect_primary("SELECT pg_catalog.pg_switch_wal()").and_return("B/89000990\n")
      expect_primary("CHECKPOINT").and_return("CHECKPOINT\n")

      described_class.switch_wal_and_checkpoint_primary(conninfo)
    end

    it "fails when the primary refuses the switch" do
      expect_primary("SELECT pg_catalog.pg_switch_wal()").and_raise(CommandFail.new("command failed: psql", "", "ERROR:  permission denied for function pg_switch_wal"))

      expect { described_class.switch_wal_and_checkpoint_primary(conninfo) }.to raise_error(CommandFail)
    end
  end

  describe ".wait_for_primary_checkpoint_replayed" do
    let(:checkpoint_lsn_sql) { "SELECT checkpoint_lsn FROM pg_catalog.pg_control_checkpoint()" }

    def expect_replay(lsn)
      expect(described_class).to receive(:_run_command).with(*psql, "SELECT pg_catalog.pg_last_wal_replay_lsn()").and_return("#{lsn}\n").ordered
    end

    it "waits for the standby to replay past the primary's checkpoint" do
      expect_primary(checkpoint_lsn_sql).and_return("B/89000990\n")
      expect_replay("B/89000990")
      expect(described_class).to receive(:sleep).with(15).ordered
      expect_replay("B/89000A08")

      described_class.wait_for_primary_checkpoint_replayed(conninfo, Time.now + 60)
    end

    it "gives up once the replay wait runs out" do
      expect_primary(checkpoint_lsn_sql).and_return("B/89000990\n")
      expect_replay("B/20000000")
      expect(described_class).to receive(:warn).with("Standby did not replay the primary checkpoint in time; backing up from an older restartpoint").ordered

      described_class.wait_for_primary_checkpoint_replayed(conninfo, Time.now - 1)
    end

    it "gives up, with the default deadline, when the primary cannot be reached" do
      expect_primary(checkpoint_lsn_sql).and_raise(CommandFail.new("command failed: psql", "", "connection refused"))
      expect(described_class).to receive(:warn).with("Could not read the primary checkpoint (connection refused); backing up from an older restartpoint").ordered

      described_class.wait_for_primary_checkpoint_replayed(conninfo)
    end
  end
end

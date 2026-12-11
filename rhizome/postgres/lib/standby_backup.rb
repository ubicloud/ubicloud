# frozen_string_literal: true

require_relative "../../common/lib/util"

class StandbyBackup
  WALG_CONFIG = "/etc/postgresql/wal-g.env"
  REPLAY_WAIT_SECONDS = 10 * 60
  POLL_SECONDS = 15

  def self.run(version, cpu_weight = nil)
    fail "Not in recovery; a primary backs up with take-backup" unless standby?

    primary_conninfo = psql("SELECT setting FROM pg_catalog.pg_settings WHERE name = 'primary_conninfo'").strip
    switch_wal_and_checkpoint_primary(primary_conninfo)
    wait_for_primary_checkpoint_replayed(primary_conninfo)

    psql("CHECKPOINT")

    # Use --wait-for-archive flag to wait for the primary to upload the Wal records
    # require for the backup to be consistent.
    cmd = ["sudo", "-u", "postgres", "wal-g", "backup-push", "/dat/#{version}/data", "--config", WALG_CONFIG, "--verify", "--wait-for-archive"]
    if cpu_weight.to_s.match?(/\A\d+\z/) && cpu_weight.to_i.positive?
      cmd.unshift("systemd-run", "--scope", "--collect", "-p", "CPUWeight=#{cpu_weight}")
    end

    r(*cmd)
  end

  def self.switch_wal_and_checkpoint_primary(conninfo)
    primary_psql(conninfo, "SELECT pg_catalog.pg_switch_wal()")
    primary_psql(conninfo, "CHECKPOINT")
  end

  def self.wait_for_primary_checkpoint_replayed(conninfo, deadline = Time.now + REPLAY_WAIT_SECONDS)
    checkpoint_lsn = parse_lsn(primary_psql(conninfo, "SELECT checkpoint_lsn FROM pg_catalog.pg_control_checkpoint()").strip)

    until parse_lsn(psql("SELECT pg_catalog.pg_last_wal_replay_lsn()").strip) > checkpoint_lsn
      if Time.now >= deadline
        warn "Standby did not replay the primary checkpoint in time; backing up from an older restartpoint"
        return
      end
      sleep POLL_SECONDS
    end
  rescue CommandFail => ex
    warn "Could not read the primary checkpoint (#{ex.stderr.strip}); backing up from an older restartpoint"
  end

  def self.standby?
    psql("SELECT pg_catalog.pg_is_in_recovery()").strip == "t"
  end

  def self.parse_lsn(lsn)
    high, low = lsn.split("/")
    (Integer(high, 16) << 32) | Integer(low, 16)
  end

  def self.primary_psql(conninfo, sql)
    r("sudo", "-u", "postgres", "psql", "-XAt", "-d", conninfo, "-c", sql)
  end

  def self.psql(sql)
    r("sudo", "-u", "postgres", "psql", "-XAt", "-c", sql)
  end
end

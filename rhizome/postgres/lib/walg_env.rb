# frozen_string_literal: true

# Environment for wal-g commands, prepended as `env VAR=value ...` after
# `sudo -u postgres`, which resets the environment.
module WalgEnv
  CONFIG_PATH = "/etc/postgresql/wal-g.env"

  def self.args(config_path = CONFIG_PATH)
    # On GCS, explicitly disabling HTTP/2 is required to avoid multiplexing
    # all wal-g streams onto one TCP connection capping a backup-fetch at ~300 MiB/s
    gcs = File.foreach(config_path).any? { |line| line.start_with?("WALG_GS_PREFIX=") }
    gcs ? ["env", "GODEBUG=http2client=0"] : []
  end
end

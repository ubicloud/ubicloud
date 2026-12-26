# frozen_string_literal: true

require_relative "../../common/lib/util"

class PostgresLockout
  def initialize(version, logger)
    @version = Integer(version)
    @logger = logger
  end

  def self.lockout_pg_hba
    # pg_hba.conf that only allows UNIX socket connections
    # and connections from ubi_replication user
    <<-PG_HBA
# PostgreSQL Client Authentication Configuration File - LOCKOUT MODE
# ================================================================
#
# This configuration restricts connections to UNIX sockets only
# and ubi_replication user for replication.

# TYPE  DATABASE        USER            ADDRESS                 METHOD
# Database administrative login by Unix domain socket
local   all             postgres                                peer map=system2postgres

# Allow connections from localhost with ubi_monitoring OS user as
# ubi_monitoring database user. Mirrors the system2monitoring map
# from rhizome/postgres/bin/configure; pg_ident is not rewritten
# during lockout, so the map still resolves.
local   all             ubi_monitoring                          peer map=system2monitoring

# Allow replication connection using special replication user for
# HA standbys (SSL connections from ubi_replication user only)
hostssl replication     ubi_replication all                     cert map=standby2replication
hostssl postgres        ubi_replication all                     cert map=standby2replication
    PG_HBA
  end

  def write_lockout_pg_hba
    config_dir = "/etc/postgresql/#{@version}/main"
    safe_write_to_file("#{config_dir}/pg_hba.conf", PostgresLockout.lockout_pg_hba)
    r "sync", "#{config_dir}/pg_hba.conf", config_dir
    @logger.info("Written lockout pg_hba.conf for PostgreSQL #{@version}")
    r "sudo", "-u", "postgres", "/usr/lib/postgresql/#{@version}/bin/pg_ctl", "reload", "-D", "/dat/#{@version}/data"
    @logger.info("Reloaded PostgreSQL #{@version} configuration to apply lockout pg_hba.conf")
  end

  def terminate_external_connections
    @logger.info("Terminating all existing connections except for the current session and ubi_replication user...")
    r "sudo -u postgres psql -c \"SELECT pg_catalog.pg_terminate_backend(pid) FROM pg_catalog.pg_stat_activity WHERE usename != 'ubi_replication' AND pid <> pg_catalog.pg_backend_pid();\""
  end

  def lockout
    write_lockout_pg_hba
    terminate_external_connections
    @logger.info("PostgreSQL #{@version} is now in lockout mode - only UNIX socket connections and ubi_replication are allowed.")
  end
end

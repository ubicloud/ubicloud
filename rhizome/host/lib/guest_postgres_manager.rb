# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "ember_config"
require "io/wait"
require "json"
require "socket"

class GuestPostgresManager
  class Error < StandardError; end

  PORT = 5432

  PROTOCOL_VERSION = 196_608

  def self.install
    r("apt-get", "update")
    r("apt-get", "-y", "install", "postgresql-client")
  end

  def initialize(slot)
    @slot = slot
  end

  def ready?
    socket = Socket.tcp(@slot.public_ip6, PORT, @slot.link_host_ip6, nil, connect_timeout: 0.2)
    body = "user\0postgres\0database\0postgres\0\0"
    socket.write([8 + body.bytesize, PROTOCOL_VERSION].pack("NN") + body)
    return false unless socket.wait_readable(1)

    case socket.read(1)
    when "R"
      true
    when "E"
      !socket.read_nonblock(4096, exception: false).to_s.include?("57P03")
    else
      false
    end
  rescue SystemCallError, IOError
    false
  ensure
    socket&.close
  end

  def wait_ready(timeout:)
    deadline = monotonic + timeout
    until ready?
      fail Error, "PostgreSQL did not accept connections within #{timeout}s" if monotonic > deadline
      sleep 0.01
    end
  end

  def configure(payload)
    superuser_password = payload["superuser_password"]
    database = payload["database"]
    sql = +""
    sql << "ALTER ROLE postgres PASSWORD #{literal(superuser_password)};\n" if superuser_password
    if database && database != "postgres"
      sql << "SELECT 'CREATE DATABASE ' || quote_ident(#{literal(database)}) " \
             "WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = #{literal(database)}) \\gexec\n"
    end
    sql << "SELECT pg_stat_reset(), pg_stat_reset_shared('wal'), pg_stat_reset_shared('bgwriter');\n" if payload["reset_statistics"]
    run_sql(sql) unless sql.empty?
  end

  STATS_QUERY = <<~SQL
    WITH clients AS (
      SELECT state FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()
    ), totals AS (
      SELECT sum(xact_commit) AS commits, sum(xact_rollback) AS rollbacks,
        sum(tup_inserted) AS rows_inserted, sum(tup_updated) AS rows_updated, sum(tup_deleted) AS rows_deleted,
        sum(deadlocks) AS deadlocks, sum(blks_hit) AS blks_hit, sum(blks_read) AS blks_read
      FROM pg_stat_database JOIN pg_database ON pg_database.oid = pg_stat_database.datid
      WHERE NOT datistemplate
    )
    SELECT json_build_object(
      'database_size_bytes', (SELECT sum(pg_database_size(oid)) FROM pg_database WHERE datallowconn AND NOT datistemplate),
      'databases', (SELECT count(*) FROM pg_database WHERE datallowconn AND NOT datistemplate),
      'connections', (SELECT count(*) FROM clients),
      'active_connections', (SELECT count(*) FROM clients WHERE state = 'active'),
      'commits', commits,
      'rollbacks', rollbacks,
      'rows_inserted', rows_inserted,
      'rows_updated', rows_updated,
      'rows_deleted', rows_deleted,
      'deadlocks', deadlocks,
      'cache_hit_ratio', round(blks_hit / nullif(blks_hit + blks_read, 0), 4),
      'wal_bytes', (SELECT wal_bytes FROM pg_stat_wal)
    )
    FROM totals
  SQL

  def stats
    JSON.parse(r("ip", "netns", "exec", @slot.netns, "env", "PGCONNECT_TIMEOUT=5",
      "psql", "-X", "-q", "-w", "-A", "-t",
      "-h", EmberConfig::GUEST_IP6, "-p", PORT.to_s, "-U", "postgres", "-d", "postgres",
      "-c", STATS_QUERY))
  end

  private

  def run_sql(sql)
    r("ip", "netns", "exec", @slot.netns, "env", "PGCONNECT_TIMEOUT=10",
      "psql", "-X", "-q", "-w", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=terse",
      "-h", EmberConfig::GUEST_IP6, "-p", PORT.to_s, "-U", "postgres", "-d", "postgres",
      "-f", "-", stdin: sql)
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def literal(value)
    value = value.to_s
    fail Error, "NUL in a SQL literal" if value.include?("\0")
    "E'#{value.gsub("\\", "\\\\\\\\").gsub("'", "''")}'"
  end
end

# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "postgres_config"
require_relative "postgres_setup"
require_relative "postgres_extensions"
require "json"
require "logger"
require "timeout"

class PostgresUpgrade
  FAILURE_PROBLEM_LINES = 10

  def initialize(version, prev_version, logger)
    @version = Integer(version)
    @prev_version = Integer(prev_version)
    @logger = logger
  end

  def create_upgrade_dir
    r "sudo", "mkdir", "-p", "/dat/upgrade/#{@version}"
    r "sudo", "chown", "postgres:postgres", "/dat/upgrade/#{@version}"
  end

  def disable_archiving(version, reload: false)
    r "echo 'archive_mode = on\narchive_command = false' | sudo tee /etc/postgresql/:version/main/conf.d/100-upgrade.conf", version: version
    r "sudo", "pg_ctlcluster", version.to_s, "main", "reload" if reload
  end

  def remove_walg_credentials
    r "sudo rm -f /etc/postgresql/wal-g.env"
    r "sudo systemctl stop wal-g", expect: [0, 1, 4, 5]
  end

  # bin/promote also uses this, for failovers outside of an upgrade, so it
  # does not depend on the versions of an upgrade.
  def self.promote(logger)
    if r("sudo -u postgres psql -t -c 'SELECT pg_catalog.pg_is_in_recovery();' 2>/dev/null || echo 't'").strip == "f"
      logger.info("Server is already promoted (not in recovery mode)")
      return
    end

    result = r("sudo -u postgres psql -t -c \"SELECT pg_promote(true, 300)\"").strip
    fail "pg_promote returned #{result.inspect}" unless result == "t"
  end

  def disable_previous_version
    r "sudo", "systemctl", "disable", "--now", "disk-full-check@#{@version}.timer"
    r "sudo", "systemctl", "disable", "--now", "io-throttle@#{@prev_version}-main.timer"
    r "sudo", "systemctl", "disable", "--now", "postgresql@#{@prev_version}-main"
  end

  def initialize_new_version
    pg_setup = PostgresSetup.new(@version)
    pg_setup.install_packages
    disable_previous_version
    pg_setup.setup_data_directory
    pg_setup.create_cluster
  end

  # pg_upgrade needs user config so settings like wal_level & max_replication_slots are there for preserved logical slots
  # Reuse PostgresConfig.format so quoting matches configure's 099-user.conf
  def apply_user_config(user_config)
    safe_write_to_file("/etc/postgresql/#{@version}/main/conf.d/099-user.conf", PostgresConfig.format(user_config))
  end

  def run_check
    run_pg_upgrade_cmd("--check")
  end

  def run_pg_upgrade
    run_pg_upgrade_cmd("--link")
  end

  def enable_new_version
    r "sudo", "systemctl", "enable", "--now", "postgresql@#{@version}-main"
    r "sudo", "systemctl", "enable", "--now", "disk-full-check@#{@version}.timer"
  end

  def wait_for_postgres_to_start
    deadline = Time.now + 60
    loop do
      r "sudo -u postgres pg_isready"
      break
    rescue
      raise "Postgres failed to start" if Time.now > deadline

      sleep 1
    end
  end

  def run_post_upgrade_scripts
    Dir.glob("/dat/upgrade/#{@version}/*.sql") do |script|
      r "sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-f", script
    end
  end

  def run_post_upgrade_extension_update
    databases = r("sudo -u postgres psql -t -c 'SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false;'").split("\n").map(&:strip)

    scripts = EXTENSION_UPGRADE_SCRIPTS.values_at(*(@prev_version + 1..@version)).compact.reduce({}, :merge)
    scripts.each do |extension, script|
      @logger.info("Running post upgrade extension update for #{extension}")
      databases.each do |database|
        installed = r("sudo", "-u", "postgres", "psql", "-d", database, "-v", "ON_ERROR_STOP=1", "-t", stdin: "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = '#{extension.gsub("'", "''")}'").strip
        if installed == "1"
          @logger.info("Running post upgrade extension update for #{extension} on database #{database}")
          r("sudo", "-u", "postgres", "psql", "-d", database, "-v", "ON_ERROR_STOP=1", stdin: script)
        end
      end
    end
  end

  def upgrade(configure_hash)
    rm_if_exists(failure_path)
    run_steps(configure_hash)
  rescue => e
    write_failure(e)
    raise
  end

  def run_steps(configure_hash)
    log_step("Creating upgrade directory")
    create_upgrade_dir
    log_step("Removing WAL-G credentials")
    remove_walg_credentials
    log_step("Disabling archiving for previous version")
    disable_archiving(@prev_version, reload: true)
    log_step("Waiting for postgres to start")
    wait_for_postgres_to_start
    log_step("Promoting previous version")
    PostgresUpgrade.promote(@logger)
    log_step("Initializing new version")
    initialize_new_version
    log_step("Applying user config to new cluster")
    apply_user_config(configure_hash["user_config"])
    log_step("Running check")
    run_check
    log_step("Running pg upgrade")
    run_pg_upgrade
    log_step("Disabling archiving for new version")
    disable_archiving(@version)
    log_step("Enabling new version")
    enable_new_version
    log_step("Waiting for postgres to start")
    wait_for_postgres_to_start
    log_step("Running post upgrade scripts")
    run_post_upgrade_scripts
    log_step("Running post upgrade extension update")
    run_post_upgrade_extension_update
  end

  def log_step(step)
    @step = step
    @logger.info(step)
  end

  def failure_path
    "/dat/upgrade/#{@version}/failure.json"
  end

  # The control plane shows this report to the user. pg_upgrade prints a
  # failed check as "<check> ... fatal", and data type checks in 17 and later
  # as "failed check: <check>", all before the paths of the files that list
  # the problem objects. The paths come in the same order as the checks.
  def write_failure(error)
    details = []
    checks = []
    (error.respond_to?(:stdout) ? error.stdout.to_s : "").each_line do |line|
      if (check = line[/failed check: (.+?)\s*\z/, 1] || line[/\A(\S.*?)\s+fatal\s*\z/, 1])
        checks << check
      elsif (path = line[%r{\A\s+(/\S+\.txt)\s*\z}, 1]) && File.exist?(path)
        check = checks.shift
        # Object names keep the encoding of their database, so they can hold
        # bytes that are not valid UTF-8.
        problems = File.readlines(path, chomp: true, encoding: "UTF-8").map { |l| l.scrub.strip }.reject(&:empty?)
        problems.each { |problem| @logger.info([check, problem].compact.join(": ")) }
        shown = problems.first(FAILURE_PROBLEM_LINES)
        shown << "#{problems.size - shown.size} more in the upgrade logs" if problems.size > shown.size
        details << {"Check" => check, "Problems" => shown.join("; ")}.compact
      end
    end
    details << {"Error" => error.message.lines.first.strip} if details.empty?
    safe_write_to_file(failure_path, JSON.generate({"step" => @step, "details" => details}))
  rescue => e
    @logger.warn("Could not write the upgrade failure report: #{e.message}")
  end

  def run_pg_upgrade_cmd(arg)
    Dir.chdir("/dat/upgrade/#{@version}") do
      r(*pg_upgrade_cmdline(arg))
    end
  end

  def pg_upgrade_cmdline(arg)
    ["sudo", "-u", "postgres", "/usr/lib/postgresql/#{@version}/bin/pg_upgrade",
      "--old-bindir", "/usr/lib/postgresql/#{@prev_version}/bin",
      "--old-datadir", "/etc/postgresql/#{@prev_version}/main/",
      "--new-bindir", "/usr/lib/postgresql/#{@version}/bin",
      "--new-datadir", "/etc/postgresql/#{@version}/main/",
      arg]
  end
end

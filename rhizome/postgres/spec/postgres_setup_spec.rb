# frozen_string_literal: true

require_relative "../lib/postgres_setup"

RSpec.describe PostgresSetup do
  let(:pg_setup) { described_class.new("17") }

  before do
    allow(pg_setup).to receive(:safe_write_to_file)
  end

  describe "#configure_memory_overcommit" do
    it "sets strict overcommit settings when strict is true" do
      # 8 GB = 8388608 KB -> kbytes = 8388608 * 0.75 * 0.8 + 2 * 1048576 = 7130317
      allow(File).to receive(:read).with("/proc/meminfo").and_return("MemTotal:        8388608 kB\n")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/sysctl.d/99-overcommit.conf", "vm.overcommit_memory=2\nvm.overcommit_kbytes=7130317\n")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit(strict: true)
    end

    it "reserves more memory for hugepages at a higher hugepage_percent" do
      # 8 GB = 8388608 KB -> non-hugepage = 8388608 * 0.50; kbytes = that * 0.8 + 2 * 1048576 = 5452595
      allow(File).to receive(:read).with("/proc/meminfo").and_return("MemTotal:        8388608 kB\n")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/sysctl.d/99-overcommit.conf", "vm.overcommit_memory=2\nvm.overcommit_kbytes=5452595\n")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit(strict: true, hugepage_percent: 50)
    end

    it "reserves 4 GiB + 2% of memory on large VMs" do
      # 256 GB = 268435456 KB -> non_hugepage = 201326592 KB
      # 201326592 - (4 * 1048576 + 268435456 * 0.02) = 191763579 (vs 0.8 factor: 163158426)
      allow(File).to receive(:read).with("/proc/meminfo").and_return("MemTotal:        268435456 kB\n")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/sysctl.d/99-overcommit.conf", "vm.overcommit_memory=2\nvm.overcommit_kbytes=191763579\n")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit(strict: true)
    end

    it "keeps the 0.8 factor on large VMs when it is looser" do
      # 64 GB = 67108864 KB at 75% hugepages -> non_hugepage = 16777216 KB
      # 16777216 * 0.8 + 2 * 1048576 = 15518925 (vs 4 GiB + 2% margin: 11240735)
      allow(File).to receive(:read).with("/proc/meminfo").and_return("MemTotal:        67108864 kB\n")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/sysctl.d/99-overcommit.conf", "vm.overcommit_memory=2\nvm.overcommit_kbytes=15518925\n")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit(strict: true, hugepage_percent: 75)
    end

    it "removes overcommit config when strict is false" do
      expect(pg_setup).to receive(:_run_command).with("sudo rm -f /etc/sysctl.d/99-overcommit.conf")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit(strict: false)
    end

    it "defaults to non-strict" do
      expect(pg_setup).to receive(:_run_command).with("sudo rm -f /etc/sysctl.d/99-overcommit.conf")
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_memory_overcommit
    end
  end

  describe "#configure_tcp_keepalive" do
    it "writes sysctl drop-in for 3 probes at 20s interval" do
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/sysctl.d/99-tcp-keepalive.conf", <<~SYSCTL)
        net.ipv4.tcp_keepalive_time=30
        net.ipv4.tcp_keepalive_probes=3
        net.ipv4.tcp_keepalive_intvl=10
      SYSCTL
      expect(pg_setup).to receive(:_run_command).with("sudo sysctl --system")
      pg_setup.configure_tcp_keepalive
    end
  end

  describe "GO_SERVICES" do
    it "sum of GOMEMLIMIT values stays within the slice MemoryHigh" do
      to_bytes = ->(s) {
        m = s.match(/\A(\d+)(MiB|GiB)\z/) or raise "unrecognized unit in #{s}"
        Integer(m[1], 10) * ((m[2] == "GiB") ? 1024**3 : 1024**2)
      }
      expect(to_bytes.call("1GiB")).to eq(1024**3)
      sum = PostgresSetup::GO_SERVICES.values.sum(&to_bytes)
      expect(sum).to be <= 2 * 1024**3 # MemoryHigh=2G on system-go_services.slice
    end
  end

  describe "#install_packages" do
    it "installs packages when the cache directory exists" do
      expect(File).to receive(:exist?).with("/var/cache/postgresql-packages/17").and_return(true)
      expect(pg_setup).to receive(:_run_command).with("sudo", "install-postgresql-packages", "17")
      pg_setup.install_packages
    end

    it "does nothing when the cache directory does not exist" do
      expect(File).to receive(:exist?).with("/var/cache/postgresql-packages/17").and_return(false)
      expect(pg_setup).not_to receive(:_run_command)
      pg_setup.install_packages
    end
  end

  describe "#setup_data_directory" do
    it "sets up data directory with correct structure" do
      expect(pg_setup).to receive(:_run_command).with("chown postgres /dat")
      expect(pg_setup).to receive(:_run_command).with("rm", "-rf", "/dat/17")
      expect(pg_setup).to receive(:_run_command).with("rm", "-rf", "/etc/postgresql/17")
      expect(pg_setup).to receive(:_run_command).with("echo data_directory\\ \\=\\ \\'/dat/17/data\\' | sudo tee /etc/postgresql-common/createcluster.d/data-dir.conf")
      expect(pg_setup).to receive(:_run_command).with("install", "-m", "0755", File.expand_path("../bin/disk-full-check", __dir__), "/usr/local/sbin/disk-full-check")
      expect(pg_setup).to receive(:_run_command).with("install", "-d", "-m", "0755", "/etc/postgresql-common/pg-logs-throttle")
      expect(pg_setup).to receive(:_run_command).with("install", "-m", "0644", File.expand_path("../lib/pg-logs-throttle/991-pg-logs-throttle.conf", __dir__), "/etc/postgresql-common/pg-logs-throttle/991-pg-logs-throttle.conf")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/disk-full-check@.service", satisfy { |s| s.include?("disk-full-check") })
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/disk-full-check@.timer", satisfy { |s| s.include?("OnBootSec=30s") })
      expect(pg_setup).to receive(:_run_command).with("sudo systemctl daemon-reload")
      expect(pg_setup).to receive(:_run_command).with("sudo", "systemctl", "enable", "--now", "disk-full-check@17.timer")
      pg_setup.setup_data_directory
    end
  end

  describe "#after_backup_fetch" do
    it "does nothing, so a restore works without deployment overrides" do
      expect(pg_setup.after_backup_fetch).to be_nil
    end
  end

  describe "#create_cluster" do
    builtin = ["--", "--locale-provider=builtin", "--builtin-locale=C.UTF-8"]

    it "creates a postgres cluster with the builtin C.UTF-8 provider" do
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "17", "main", "--port=5432", *builtin)
      pg_setup.create_cluster
    end

    it "uses the builtin provider on 18" do
      pg_setup = described_class.new("18")
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "18", "main", "--port=5432", *builtin)
      pg_setup.create_cluster
    end

    it "handles the integer version passed by the upgrade path" do
      pg_setup = described_class.new(18)
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "18", "main", "--port=5432", *builtin)
      pg_setup.create_cluster
    end

    it "keeps the libc provider on 16, which has no builtin provider" do
      pg_setup = described_class.new("16")
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "16", "main", "--port=5432", "--locale=C.UTF8")
      pg_setup.create_cluster
    end
  end

  describe "#configure_journald" do
    it "writes the drop-in, restarts journald, purges rsyslog and reclaims what it wrote" do
      expect(File).to receive(:exist?).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(false)
      expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/journald.conf.d")
      expect(pg_setup).to receive(:safe_write_to_file).with(PostgresSetup::JOURNALD_CONF_PATH, <<~JOURNALD)
        [Journal]
        Storage=persistent
        SystemMaxUse=1G
        SystemMaxFileSize=64M
        MaxRetentionSec=1month
        SplitMode=none
        Compress=yes
        ForwardToSyslog=no
      JOURNALD
      expect(pg_setup).to receive(:_run_command).with("systemctl", "restart", "systemd-journald")
      expect(pg_setup).to receive(:_run_command).with("journalctl", "--rotate")
      expect(pg_setup).to receive(:_run_command).with("journalctl", "--vacuum-size=1G")
      expect(File).to receive(:exist?).with("/usr/sbin/rsyslogd").and_return(true)
      expect(pg_setup).to receive(:_run_command).with("env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "purge", "-y", "rsyslog")
      expect(Dir).to receive(:glob).with(PostgresSetup::RSYSLOG_LOGS_GLOB).and_return(["/var/log/syslog", "/var/log/syslog.1", "/var/log/auth.log.2.gz"])
      expect(FileUtils).to receive(:rm_f).with(["/var/log/syslog", "/var/log/syslog.1", "/var/log/auth.log.2.gz"])

      pg_setup.configure_journald
    end

    it "skips the write and the journald restart when the drop-in already matches" do
      expect(File).to receive(:exist?).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(true)
      expect(File).to receive(:read).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(PostgresSetup::JOURNALD_CONF)
      expect(pg_setup).not_to receive(:safe_write_to_file)
      expect(File).to receive(:exist?).with("/usr/sbin/rsyslogd").and_return(false)

      pg_setup.configure_journald
    end

    it "rewrites the drop-in when the content differs" do
      expect(File).to receive(:exist?).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(true)
      expect(File).to receive(:read).with(PostgresSetup::JOURNALD_CONF_PATH).and_return("[Journal]\nStorage=persistent\nSystemMaxUse=4G\nCompress=yes\nForwardToSyslog=no\n")
      expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/journald.conf.d")
      expect(pg_setup).to receive(:safe_write_to_file).with(PostgresSetup::JOURNALD_CONF_PATH, PostgresSetup::JOURNALD_CONF)
      expect(pg_setup).to receive(:_run_command).with("systemctl", "restart", "systemd-journald")
      expect(pg_setup).to receive(:_run_command).with("journalctl", "--rotate")
      expect(pg_setup).to receive(:_run_command).with("journalctl", "--vacuum-size=1G")
      expect(File).to receive(:exist?).with("/usr/sbin/rsyslogd").and_return(false)

      pg_setup.configure_journald
    end

    it "leaves rsyslog alone on a server built from an image that has none" do
      expect(File).to receive(:exist?).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(true)
      expect(File).to receive(:read).with(PostgresSetup::JOURNALD_CONF_PATH).and_return(PostgresSetup::JOURNALD_CONF)
      expect(File).to receive(:exist?).with("/usr/sbin/rsyslogd").and_return(false)
      expect(Dir).not_to receive(:glob)
      expect(FileUtils).not_to receive(:rm_f)

      pg_setup.configure_journald
    end

    it "covers every file the stock rsyslog config writes" do
      stock_paths = [
        "/var/log/syslog", "/var/log/mail.info", "/var/log/mail.warn", "/var/log/mail.err",
        "/var/log/mail.log", "/var/log/daemon.log", "/var/log/kern.log", "/var/log/auth.log",
        "/var/log/user.log", "/var/log/lpr.log", "/var/log/cron.log", "/var/log/debug",
        "/var/log/messages",
      ]
      stock_paths.each do |path|
        expect(File.fnmatch?(PostgresSetup::RSYSLOG_LOGS_GLOB, path, File::FNM_EXTGLOB)).to be(true), "#{path} not covered"
        expect(File.fnmatch?(PostgresSetup::RSYSLOG_LOGS_GLOB, "#{path}.2.gz", File::FNM_EXTGLOB)).to be(true), "#{path}.2.gz not covered"
      end
    end

    it "does not match unrelated files under /var/log" do
      ["/var/log/postgresql.log", "/var/log/journal", "/var/log/wtmp", "/var/log/dpkg.log"].each do |path|
        expect(File.fnmatch?(PostgresSetup::RSYSLOG_LOGS_GLOB, path, File::FNM_EXTGLOB)).to be(false), "#{path} matched"
      end
    end
  end

  describe "#configure_needrestart" do
    let(:path) { "/etc/needrestart/conf.d/82-clover-postgres.conf" }

    it "excludes the database services from automatic restarts" do
      expect(PostgresSetup::NEEDRESTART_CONF).to eq(<<~'CONF')
        $nrconf{override_rc}{qr(^postgresql@.+\.service$)} = 0;
        $nrconf{override_rc}{qr(^pgbouncer@.+\.service$)} = 0;
      CONF
    end

    it "writes the override" do
      expect(File).to receive(:exist?).with(path).and_return(false)
      expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/needrestart/conf.d")
      expect(pg_setup).to receive(:safe_write_to_file).with(path, PostgresSetup::NEEDRESTART_CONF)

      pg_setup.configure_needrestart
    end

    it "skips the write when the override already matches" do
      expect(File).to receive(:exist?).with(path).and_return(true)
      expect(File).to receive(:read).with(path).and_return(PostgresSetup::NEEDRESTART_CONF)
      expect(pg_setup).not_to receive(:safe_write_to_file)
      expect(pg_setup).not_to receive(:_run_command)

      pg_setup.configure_needrestart
    end

    it "rewrites an override whose content differs" do
      expect(File).to receive(:exist?).with(path).and_return(true)
      expect(File).to receive(:read).with(path).and_return("$nrconf{restart} = 'l';\n")
      expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/needrestart/conf.d")
      expect(pg_setup).to receive(:safe_write_to_file).with(path, PostgresSetup::NEEDRESTART_CONF)

      pg_setup.configure_needrestart
    end
  end

  describe "#quiet_periodic_units" do
    let(:dropin) { PostgresSetup::PERIODIC_UNIT_DROPIN }
    let(:units) { PostgresSetup::PERIODIC_UNITS }

    def dropin_path(unit) = "/etc/systemd/system/#{unit}.d/50-quiet-journal.conf"

    it "raises the unit's own output to notice so LogLevelMax keeps it and drops only systemd's" do
      expect(dropin).to eq("[Service]\nSyslogLevel=notice\nLogLevelMax=notice\n")
      expect(units).to contain_exactly("postgres-metrics.service", "io-throttle@.service", "disk-full-check@.service")
    end

    it "writes a drop-in per unit and reloads systemd" do
      units.each do |unit|
        expect(File).to receive(:exist?).with(dropin_path(unit)).and_return(false)
        expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/system/#{unit}.d")
        expect(pg_setup).to receive(:safe_write_to_file).with(dropin_path(unit), dropin)
      end
      expect(pg_setup).to receive(:_run_command).with("systemctl", "daemon-reload")

      pg_setup.quiet_periodic_units
    end

    it "skips the reload when every drop-in already matches" do
      units.each do |unit|
        expect(File).to receive(:exist?).with(dropin_path(unit)).and_return(true)
        expect(File).to receive(:read).with(dropin_path(unit)).and_return(dropin)
      end
      expect(pg_setup).not_to receive(:safe_write_to_file)
      expect(pg_setup).not_to receive(:_run_command)

      pg_setup.quiet_periodic_units
    end

    it "rewrites a drop-in whose content differs" do
      units.each do |unit|
        expect(File).to receive(:exist?).with(dropin_path(unit)).and_return(true)
        expect(File).to receive(:read).with(dropin_path(unit)).and_return((unit == units.first) ? "[Service]\nLogLevelMax=info\n" : dropin)
      end
      expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/system/#{units.first}.d")
      expect(pg_setup).to receive(:safe_write_to_file).with(dropin_path(units.first), dropin)
      expect(pg_setup).to receive(:_run_command).with("systemctl", "daemon-reload")

      pg_setup.quiet_periodic_units
    end
  end

  describe "#configure_postgres_service" do
    it "writes the override, which fails a start that leaves no postmaster of that version behind" do
      expect(pg_setup).to receive(:_run_command).with("mkdir -p /etc/systemd/system/postgresql@.service.d").ordered
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/postgresql@.service.d/override.conf", <<~CONF).ordered
        [Service]
        ExecStartPre=/home/ubi/postgres/bin/configure-hugepages %i
        ExecStartPost=/bin/sh -c 'v=%i; pgrep -f "^/usr/lib/postgresql/$${v%%-*}/bin/postgres " > /dev/null; [ $$? -ne 1 ]'
        # Enable cgroup delegation to allow I/O throttling with child cgroups
        Delegate=yes
        LimitNOFILE=65536
      CONF

      pg_setup.configure_postgres_service
    end

    {"finds a postmaster" => [0, true], "finds none" => [1, false], "cannot look" => [3, true]}.each do |result, (exit_code, success)|
      it "#{success ? "lets the start go on" : "fails the start"} if pgrep #{result}" do
        script = PostgresSetup::POSTGRES_SERVICE_OVERRIDE[/^ExecStartPost=\/bin\/sh -c '(.*)'$/, 1].gsub("$$", "$").gsub("%%", "%").sub("%i", "17-main")
        pgrep = "pgrep() { [ \"$2\" = '^/usr/lib/postgresql/17/bin/postgres ' ] && return #{exit_code}; return 1; }"
        expect(system("/bin/sh", "-c", "#{pgrep}; #{script}")).to be success
      end
    end
  end

  describe "#configure_service_slice" do
    def override_for(svc, lim)
      content = <<~OVERRIDE
        [Unit]
        StartLimitIntervalSec=0

        [Service]
        Slice=system-go_services.slice
        Restart=always
        RestartSec=5
        Environment=GOMEMLIMIT=#{lim}
      OVERRIDE
      content += PostgresSetup::POSTGRES_EXPORTER_ENVIRONMENT if svc == "postgres_exporter"
      content
    end

    def expect_slice_and_reload
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/system-go_services.slice", <<~SLICE)
        [Slice]
        MemoryHigh=2G
        MemoryMax=2560M
      SLICE
      expect(pg_setup).to receive(:_run_command).with("systemctl daemon-reload")
      expect(pg_setup).to receive(:_run_command).with("systemctl set-property system-go_services.slice MemoryHigh=2G MemoryMax=2560M")
    end

    before do
      allow(File).to receive(:file?).and_call_original
      allow(File).to receive(:read).and_call_original
    end

    it "gives only postgres_exporter a statement timeout, quoted for systemd" do
      expect(PostgresSetup::POSTGRES_EXPORTER_ENVIRONMENT).to eq(%(Environment="PGOPTIONS=-c statement_timeout=5000"\n))
      expect(override_for("postgres_exporter", "384MiB")).to end_with(%(Environment="PGOPTIONS=-c statement_timeout=5000"\n))
      expect(override_for("node_exporter", "128MiB")).to end_with("Environment=GOMEMLIMIT=128MiB\n")
    end

    it "writes slice + drop-ins, reloads, sets slice property, restarts only services not yet in the slice" do
      expect_slice_and_reload
      PostgresSetup::GO_SERVICES.each do |svc, lim|
        path = "/etc/systemd/system/#{svc}.service.d/override.conf"
        allow(File).to receive(:file?).with(path).and_return(true)
        allow(File).to receive(:read).with(path).and_return(override_for(svc, lim))
        expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/system/#{svc}.service.d")
        expect(pg_setup).to receive(:safe_write_to_file).with(path, override_for(svc, lim))
      end

      # First two services already in system-go_services.slice -> skip restart.
      # Last two still in system.slice / missing -> try-restart.
      slices = ["system-go_services.slice", "system-go_services.slice", "system.slice", ""]
      PostgresSetup::GO_SERVICES.each_key.with_index do |svc, i|
        expect(pg_setup).to receive(:_run_command).with("systemctl", "show", "#{svc}.service", "-p", "Slice", "--value").and_return("#{slices[i]}\n")
        if slices[i] != "system-go_services.slice"
          expect(pg_setup).to receive(:_run_command).with("systemctl", "try-restart", "#{svc}.service")
        end
      end

      pg_setup.configure_service_slice
    end

    it "restarts a service already in the slice when its drop-in changed" do
      expect_slice_and_reload
      changed = ["postgres_exporter", "node_exporter"]
      PostgresSetup::GO_SERVICES.each do |svc, lim|
        path = "/etc/systemd/system/#{svc}.service.d/override.conf"
        case svc
        when "postgres_exporter"
          # Drop-in from before the timeout was added.
          allow(File).to receive(:file?).with(path).and_return(true)
          allow(File).to receive(:read).with(path).and_return(override_for(svc, lim).sub(PostgresSetup::POSTGRES_EXPORTER_ENVIRONMENT, ""))
        when "node_exporter"
          allow(File).to receive(:file?).with(path).and_return(false)
        else
          allow(File).to receive(:file?).with(path).and_return(true)
          allow(File).to receive(:read).with(path).and_return(override_for(svc, lim))
        end
        expect(pg_setup).to receive(:_run_command).with("mkdir", "-p", "/etc/systemd/system/#{svc}.service.d")
        expect(pg_setup).to receive(:safe_write_to_file).with(path, override_for(svc, lim))
      end

      PostgresSetup::GO_SERVICES.each_key do |svc|
        expect(pg_setup).to receive(:_run_command).with("systemctl", "show", "#{svc}.service", "-p", "Slice", "--value").and_return("system-go_services.slice\n")
        expect(pg_setup).to receive(:_run_command).with("systemctl", "try-restart", "#{svc}.service") if changed.include?(svc)
      end

      pg_setup.configure_service_slice
    end
  end
end

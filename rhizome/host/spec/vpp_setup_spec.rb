# frozen_string_literal: true

require_relative "../lib/vpp_setup"

RSpec.describe VppSetup do
  subject(:vpp) { described_class.new }

  let(:version) { "26.10" }
  let(:dir) { "/opt/vpp/#{version}" }
  let(:lock) { instance_double(File) }
  let(:triplet) { Arch.render(x64: "x86_64-linux-gnu", arm64: "aarch64-linux-gnu") }
  let(:lib_dir) { "#{dir}/usr/lib/#{triplet}" }
  let(:vppctl) { "#{dir}/usr/bin/vppctl" }
  let(:probe) do
    ["timeout", described_class::PROBE_TIMEOUT.to_s, "env", "LD_LIBRARY_PATH=#{lib_dir}",
      vppctl, "-s", described_class::CLI_SOCK, "show", "version"]
  end
  let(:journal_command) { ["journalctl", "-u", described_class::SERVICE, "-n", "20", "--no-pager"] }
  let(:pid_command) { ["systemctl", "show", "-p", "MainPID", "--value", described_class::SERVICE] }
  let(:url) { "https://example.com/vpp.tar.gz" }
  let(:sha256) { "abc" }
  let(:tmpdir) { "/opt/vpp/download123" }
  let(:tarball) { "#{tmpdir}/vpp.tar.gz" }
  let(:staging) { "#{tmpdir}/root" }
  let(:commands) { [] }
  let(:calls) { [] }
  let(:tar_command) { ["tar", "-xzf", tarball, "-C", staging, "--no-same-owner"] }
  let(:sync_command) { ["sync", "-f", staging] }
  let(:daemon_reload) { ["systemctl", "daemon-reload"] }
  let(:enable_command) { ["systemctl", "enable", described_class::SERVICE] }
  let(:restart_command) { ["systemctl", "restart", described_class::SERVICE] }
  let(:start_command) { ["systemctl", "start", described_class::SERVICE] }
  let(:disable_command) { ["systemctl", "disable", "--now", described_class::SERVICE] }

  def stub_commands(outputs)
    allow(vpp).to receive(:_run_command) do |*command, **kw|
      calls << command
      commands << (kw.empty? ? command : [*command, kw])
      outputs.fetch(command, "")
    end
  end

  def expect_lock
    expect(File).to receive(:open).with(described_class::LOCK_PATH, File::RDWR | File::CREAT).and_yield(lock)
    expect(lock).to receive(:flock).with(File::LOCK_EX) { calls << :lock }
  end

  def expect_download
    expect(File).to receive(:exist?).with(dir).and_return(false)
    expect(FileUtils).to receive(:mkdir_p).with(described_class::ROOT) { calls << :mkdir_root }
    expect(Dir).to receive(:mktmpdir).with("download", described_class::ROOT).and_yield(tmpdir)
    expect(vpp).to receive(:curl_file).with(url, tarball) do
      calls << :curl
      sha256
    end
    expect(File).to receive(:zero?).with(tarball).and_return(false)
    expect(FileUtils).to receive(:mkdir).with(staging) { calls << :mkdir_staging }
    expect(File).to receive(:rename).with(staging, dir) { calls << :rename }
  end

  def expect_installed(conf, unit_text)
    expect(File).to receive(:read).with(described_class::CONF_PATH) do
      raise Errno::ENOENT if conf == :missing

      conf
    end
    expect(File).to receive(:read).with(described_class::UNIT_PATH) do
      raise Errno::ENOENT if unit_text == :missing

      unit_text
    end
  end

  def expect_config_write
    expect(FileUtils).to receive(:mkdir_p).with(described_class::CONF_DIR) { calls << :mkdir_conf }
    expect(File).to receive(:write).with(described_class::CONF_PATH, vpp.startup_conf(2, [46, 94])) { calls << :conf }
    expect(File).to receive(:write).with(described_class::UNIT_PATH, vpp.unit(version, 2, [46, 94])) { calls << :unit }
  end

  def expect_no_download
    expect(File).to receive(:exist?).with(dir).and_return(true)
    expect(Dir).not_to receive(:mktmpdir)
    expect(vpp).not_to receive(:curl_file)
  end

  def expect_children(*entries)
    expect(Dir).to receive(:children).with(described_class::ROOT).and_return(entries)
  end

  def expect_worker_threads(workers = {100 => ["vpp_main", nil], 101 => ["vpp_wk_0", "46"], 102 => ["vpp_wk_1", "94"]})
    expect(Dir).to receive(:glob).with("/proc/1234/task/*/comm") do
      calls << :workers
      workers.keys.map { |tid| "/proc/1234/task/#{tid}/comm" }
    end
    workers.each do |tid, (comm, cpus)|
      expect(File).to receive(:read).with("/proc/1234/task/#{tid}/comm").and_return("#{comm}\n")
      expect(File).to receive(:read).with("/proc/1234/task/#{tid}/status").and_return("Cpus_allowed_list:\t#{cpus}\n") if cpus
    end
  end

  describe "#dir" do
    it "puts the version under the install root" do
      expect(vpp.dir(version)).to eq(dir)
    end
  end

  describe "#bin" do
    it "names the relocated vpp binary" do
      expect(vpp.bin(version)).to eq("#{dir}/usr/bin/vpp")
    end
  end

  describe "#vppctl" do
    it "names the relocated vppctl binary" do
      expect(vpp.vppctl(version)).to eq(vppctl)
    end
  end

  describe "#lib_dir" do
    it "names the library directory for the host triplet" do
      expect(vpp.lib_dir(version)).to eq(lib_dir)
    end
  end

  describe "#startup_conf" do
    it "keeps the main thread small, pins the workers, and the buffer pool in small pages" do
      expect(vpp.startup_conf(2, [46, 94])).to eq(<<~CONF)
        unix {
          nodaemon
          cli-listen /run/vpp/cli.sock
          poll-sleep-usec 1000
        }
        cpu {
          main-core 2
          corelist-workers 46,94
        }
        memory {
          main-heap-size 128M
          default-hugepage-size 2M
        }
        buffers {
          buffers-per-numa 16384
          page-size 4K
        }
        plugins {
          plugin default { disable }
        }
      CONF
    end
  end

  describe "#unit" do
    it "runs the relocated binary with the host triplet libraries on the main cpu and its workers" do
      expect(vpp.unit(version, 2, [46, 94])).to eq(<<~UNIT)
        [Unit]
        Description=VPP dataplane
        After=network.target

        [Service]
        Type=simple
        RuntimeDirectory=vpp
        Environment=LD_LIBRARY_PATH=#{lib_dir}
        ExecStart=#{dir}/usr/bin/vpp -c /etc/ubicloud-vpp/startup.conf
        CPUAffinity=2,46,94
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=multi-user.target
      UNIT
    end
  end

  describe "#download" do
    it "skips the download when the version directory exists" do
      expect(File).to receive(:exist?).with(dir).and_return(true)
      expect(Dir).not_to receive(:mktmpdir)
      expect(vpp).not_to receive(:curl_file)

      vpp.download(version, url, sha256)
    end

    it "verifies the digest, extracts, syncs, and publishes the directory by rename" do
      expect(File).to receive(:exist?).with(dir).and_return(false)
      expect(FileUtils).to receive(:mkdir_p).with(described_class::ROOT)
      expect(Dir).to receive(:mktmpdir).with("download", described_class::ROOT).and_yield(tmpdir)
      expect(vpp).to receive(:curl_file).with(url, tarball).and_return(sha256)
      expect(File).to receive(:zero?).with(tarball).and_return(false)
      expect(FileUtils).to receive(:mkdir).with(staging)
      stub_commands({})
      expect(File).to receive(:rename).with(staging, dir) { calls << :rename }

      vpp.download(version, url, sha256)
      expect(calls).to eq([tar_command, sync_command, :rename])
    end

    it "fails without extracting or renaming when the digest does not match" do
      expect(File).to receive(:exist?).with(dir).and_return(false)
      expect(FileUtils).to receive(:mkdir_p).with(described_class::ROOT)
      expect(Dir).to receive(:mktmpdir).with("download", described_class::ROOT).and_yield(tmpdir)
      expect(vpp).to receive(:curl_file).with(url, tarball).and_return("def")
      expect(File).to receive(:zero?).with(tarball).and_return(false)
      expect(FileUtils).not_to receive(:mkdir)
      expect(vpp).not_to receive(:_run_command)
      expect(File).not_to receive(:rename)

      expect { vpp.download(version, url, sha256) }.to raise_error(RuntimeError, "Invalid SHA-256 digest")
    end

    it "fails clearly when the URL returns an empty file" do
      expect(File).to receive(:exist?).with(dir).and_return(false)
      expect(FileUtils).to receive(:mkdir_p).with(described_class::ROOT)
      expect(Dir).to receive(:mktmpdir).with("download", described_class::ROOT).and_yield(tmpdir)
      expect(vpp).to receive(:curl_file).with(url, tarball).and_return("")
      expect(File).to receive(:zero?).with(tarball).and_return(true)
      expect(FileUtils).not_to receive(:mkdir)
      expect(vpp).not_to receive(:_run_command)
      expect(File).not_to receive(:rename)

      expect { vpp.download(version, url, sha256) }.to raise_error(RuntimeError, "Downloaded nothing from the VPP package URL")
    end
  end

  describe "#write_config" do
    it "leaves matching files alone" do
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 2, [46, 94]))
      expect(FileUtils).not_to receive(:mkdir_p)
      expect(File).not_to receive(:write)
      expect(vpp).not_to receive(:_run_command)

      expect(vpp.write_config(version, 2, [46, 94])).to be false
    end

    it "rewrites both files and reloads when the unit differs" do
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 1, [46, 94]))
      expect_config_write
      stub_commands(daemon_reload => "")

      expect(vpp.write_config(version, 2, [46, 94])).to be true
      expect(calls).to eq([:mkdir_conf, :conf, :unit, daemon_reload])
    end

    it "rewrites both files and reloads when only the config differs" do
      expect_installed(vpp.startup_conf(1, [46, 94]), vpp.unit(version, 2, [46, 94]))
      expect_config_write
      stub_commands(daemon_reload => "")

      expect(vpp.write_config(version, 2, [46, 94])).to be true
      expect(calls).to eq([:mkdir_conf, :conf, :unit, daemon_reload])
    end

    it "writes both files when neither is installed" do
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(daemon_reload => "")

      expect(vpp.write_config(version, 2, [46, 94])).to be true
      expect(calls).to eq([:mkdir_conf, :conf, :unit, daemon_reload])
    end
  end

  describe "#remove_old_versions" do
    it "removes every installed version except the current one" do
      expect_children("25.08", version)
      expect(FileUtils).to receive(:rm_rf).with("/opt/vpp/25.08") { calls << :rm_old }
      expect(FileUtils).not_to receive(:rm_rf).with(dir)

      vpp.remove_old_versions(version)
      expect(calls).to eq([:rm_old])
    end
  end

  describe "#cli_ready?" do
    it "is true when the CLI answers with the VPP version" do
      stub_commands(probe => "vpp v26.10-release built by root\n")

      expect(vpp.cli_ready?(version)).to be true
      expect(commands).to eq([probe])
    end

    it "is false when the CLI answers without a version" do
      stub_commands(probe => "")

      expect(vpp.cli_ready?(version)).to be false
    end

    it "is false when the CLI command fails" do
      expect(vpp).to receive(:_run_command).with(*probe)
        .and_raise(CommandFail.new("vppctl failed", "", "connection refused"))

      expect(vpp.cli_ready?(version)).to be false
    end

    it "is false when the probe times out" do
      expect(vpp).to receive(:_run_command).with(*probe)
        .and_raise(CommandFail.new("command failed: timeout 2 env", "", ""))

      expect(vpp.cli_ready?(version)).to be false
    end
  end

  describe "#wait_cli" do
    it "returns without sleeping when the CLI is ready" do
      expect(vpp).to receive(:_run_command).with(*probe).once do |*command|
        commands << command
        "vpp v26.10-release built by root\n"
      end
      expect(vpp).not_to receive(:sleep)

      vpp.wait_cli(version)
      expect(commands).to eq([probe])
    end

    it "sleeps once when the CLI answers on the second try" do
      outputs = ["", "vpp v26.10-release built by root\n"]
      expect(vpp).to receive(:_run_command).with(*probe).twice do |*command|
        commands << command
        outputs.shift
      end
      expect(vpp).to receive(:sleep).with(1).once

      vpp.wait_cli(version)
      expect(commands).to eq([probe, probe])
    end

    it "fails with the journal after exhausting the retries" do
      tries = described_class::CLI_TRIES
      expect(vpp).to receive(:_run_command).with(*probe).exactly(tries).times do |*command|
        commands << command
        ""
      end
      expect(vpp).to receive(:sleep).with(1).exactly(tries).times
      journal = "main: vpp died\n"
      expect(vpp).to receive(:_run_command).with(*journal_command).and_return(journal)

      expect { vpp.wait_cli(version) }.to raise_error(
        RuntimeError, "VPP did not answer on #{described_class::CLI_SOCK}\n#{journal}",
      )
      expect(commands).to eq([probe] * tries)
    end
  end

  describe "#main_pid" do
    it "returns the service main pid" do
      stub_commands(pid_command => "1234\n")

      expect(vpp.main_pid).to eq("1234")
      expect(commands).to eq([pid_command])
    end
  end

  describe "#check_footprint" do
    it "passes when VPP holds no hugepages and stays under the RSS limit" do
      expect(File).to receive(:read).with("/proc/1234/status").once
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    204800 kB\n")

      expect(vpp.check_footprint("1234")).to be_nil
    end

    it "fails when VPP holds hugepages" do
      expect(File).to receive(:read).with("/proc/1234/status").once
        .and_return("HugetlbPages:\t 1048576 kB\nVmRSS:\t    1024 kB\n")

      expect { vpp.check_footprint("1234") }.to raise_error(
        described_class::ResourceViolation, "VPP holds hugepages, which belong to the VMs",
      )
    end

    it "fails when VPP uses more resident memory than allowed" do
      expect(File).to receive(:read).with("/proc/1234/status").once
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t 204801 kB\n")

      expect { vpp.check_footprint("1234") }.to raise_error(
        described_class::ResourceViolation, "VPP uses 204801 kB of memory, more than 204800 kB",
      )
    end
  end

  describe "#check_workers" do
    it "passes when every worker is allowed on its own cpu" do
      expect_worker_threads
      expect(File).not_to receive(:read).with("/proc/1234/task/100/status")

      expect(vpp.check_workers("1234", [46, 94])).to be_nil
    end

    it "fails when a worker is allowed on more than its cpu" do
      expect_worker_threads(100 => ["vpp_main", nil], 101 => ["vpp_wk_0", "46"], 102 => ["vpp_wk_1", "0-95"])

      expect { vpp.check_workers("1234", [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP workers are allowed on cpus 0-95,46, expected 46,94",
      )
    end

    it "fails when a worker thread is missing" do
      expect_worker_threads(100 => ["vpp_main", nil], 101 => ["vpp_wk_0", "46"])

      expect { vpp.check_workers("1234", [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP workers are allowed on cpus 46, expected 46,94",
      )
    end
  end

  describe "#verify" do
    it "probes the CLI, reads the pid, checks the footprint, then the workers" do
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status") do
        calls << :footprint
        "HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n"
      end
      expect_worker_threads

      vpp.verify(version, [46, 94])
      expect(calls).to eq([probe, pid_command, :footprint, :workers])
    end
  end

  describe "#install" do
    it "downloads, writes the config and unit, enables VPP, and verifies it in order" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect_lock
      expect_download
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n")
      expect_worker_threads
      expect_children(version)
      expect(FileUtils).not_to receive(:rm_f)
      expect(FileUtils).not_to receive(:rm_rf)

      vpp.install(version, url, sha256, 2, [46, 94])
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        :workers,
      ])
    end

    it "removes the service when the CLI never answers" do
      journal = "main: vpp died\n"
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false, true)
      expect_lock
      expect_download
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(probe => "", journal_command => journal)
      expect(vpp).to receive(:sleep).with(1).exactly(described_class::CLI_TRIES).times
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        RuntimeError, "VPP did not answer on #{described_class::CLI_SOCK}\n#{journal}",
      )
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        *([probe] * described_class::CLI_TRIES),
        journal_command,
        disable_command,
        :rm_unit,
        daemon_reload,
      ])
    end

    it "removes the service when VPP holds hugepages" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false, true)
      expect_lock
      expect_download
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t 1048576 kB\nVmRSS:\t    1024 kB\n")
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(FileUtils).not_to receive(:rm_rf)
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP holds hugepages, which belong to the VMs",
      )
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        disable_command,
        :rm_unit,
        daemon_reload,
      ])
    end

    it "removes the service when VPP uses too much memory" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false, true)
      expect_lock
      expect_download
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t 204801 kB\n")
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(FileUtils).not_to receive(:rm_rf)
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP uses 204801 kB of memory, more than 204800 kB",
      )
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        disable_command,
        :rm_unit,
        daemon_reload,
      ])
    end

    it "fails before writing or starting anything when the digest does not match" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(File).to receive(:exist?).with(dir).and_return(false)
      expect_lock
      expect(FileUtils).to receive(:mkdir_p).with(described_class::ROOT) { calls << :mkdir_root }
      expect(Dir).to receive(:mktmpdir).with("download", described_class::ROOT).and_yield(tmpdir)
      expect(vpp).to receive(:curl_file).with(url, tarball) do
        calls << :curl
        "def"
      end
      expect(File).to receive(:zero?).with(tarball).and_return(false)
      expect(FileUtils).not_to receive(:mkdir)
      expect(File).not_to receive(:rename)
      expect(File).not_to receive(:read)
      expect(File).not_to receive(:write)
      expect(vpp).not_to receive(:_run_command)
      expect(FileUtils).not_to receive(:rm_f)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(RuntimeError, "Invalid SHA-256 digest")
      expect(calls).to eq([:lock, :mkdir_root, :curl])
    end

    it "starts an installed unit for the same version without downloading or writing" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 2, [46, 94]))
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n")
      expect(FileUtils).not_to receive(:mkdir_p)
      expect(FileUtils).not_to receive(:mkdir)
      expect(File).not_to receive(:write)
      expect(FileUtils).not_to receive(:rm_f)
      expect_worker_threads
      expect_children(version)
      expect(FileUtils).not_to receive(:rm_rf)

      vpp.install(version, url, sha256, 2, [46, 94])
      expect(calls).to eq([:lock, enable_command, start_command, probe, pid_command, :workers])
    end

    it "rewrites the config and unit when another main cpu is on disk" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(1, [46, 94]), vpp.unit(version, 1, [46, 94]))
      expect_config_write
      stub_commands(daemon_reload => "", probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n")
      expect_worker_threads
      expect_children(version)
      expect(FileUtils).not_to receive(:rm_f)
      expect(FileUtils).not_to receive(:rm_rf)

      vpp.install(version, url, sha256, 2, [46, 94])
      expect(calls).to eq([
        :lock,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        :workers,
      ])
    end

    it "removes the config when daemon-reload fails on an existing unit" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(1, [46, 94]), vpp.unit(version, 1, [46, 94]))
      expect_config_write
      expect(vpp).to receive(:_run_command).with(*daemon_reload) do
        calls << daemon_reload
        raise CommandFail.new("systemctl daemon-reload failed", "", "bus error")
      end
      expect(FileUtils).to receive(:rm_f).with(described_class::CONF_PATH) { calls << :rm_conf }
      expect(FileUtils).not_to receive(:rm_f).with(described_class::UNIT_PATH)
      expect(Dir).not_to receive(:children)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(CommandFail)
      expect(calls).to eq([:lock, :mkdir_conf, :conf, :unit, daemon_reload, :rm_conf])
    end

    it "removes the config when systemctl start fails on an existing unit" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 2, [46, 94]))
      expect(FileUtils).not_to receive(:mkdir_p)
      expect(FileUtils).not_to receive(:mkdir)
      expect(File).not_to receive(:write)
      expect(vpp).to receive(:_run_command).with(*enable_command) { calls << enable_command }
      expect(vpp).to receive(:_run_command).with(*start_command) do
        calls << start_command
        raise CommandFail.new("systemctl start failed", "", "job failed")
      end
      expect(FileUtils).to receive(:rm_f).with(described_class::CONF_PATH) { calls << :rm_conf }
      expect(FileUtils).not_to receive(:rm_f).with(described_class::UNIT_PATH)
      expect(Dir).not_to receive(:children)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(CommandFail)
      expect(calls).to eq([:lock, enable_command, start_command, :rm_conf])
    end

    it "removes an existing unit that holds hugepages, then re-raises" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).twice.and_return(true, true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 2, [46, 94]))
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t 1048576 kB\nVmRSS:\t    1024 kB\n")
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(FileUtils).not_to receive(:rm_rf)
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP holds hugepages, which belong to the VMs",
      )
      expect(calls).to eq([:lock, enable_command, start_command, probe, pid_command, disable_command, :rm_unit, daemon_reload])
    end

    it "leaves an existing unit as found when the CLI never answers" do
      journal = "main: vpp died\n"
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_no_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit(version, 2, [46, 94]))
      stub_commands(probe => "", journal_command => journal)
      expect(vpp).to receive(:sleep).with(1).exactly(described_class::CLI_TRIES).times
      expect(FileUtils).not_to receive(:rm_f)
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        RuntimeError, "VPP did not answer on #{described_class::CLI_SOCK}\n#{journal}",
      )
      expect(calls).to eq([:lock, enable_command, start_command, *([probe] * described_class::CLI_TRIES), journal_command])
    end

    it "replaces a unit installed for another version and removes the old install" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit("25.08", 2, [46, 94]))
      expect_config_write
      stub_commands(daemon_reload => "", probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n")
      expect_worker_threads
      expect_children("25.08", version)
      expect(FileUtils).to receive(:rm_rf).with("/opt/vpp/25.08") { calls << :rm_old }
      expect(FileUtils).not_to receive(:rm_f)

      vpp.install(version, url, sha256, 2, [46, 94])
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        :workers,
        :rm_old,
      ])
    end

    it "keeps the config and unit when a replaced unit's CLI never answers" do
      journal = "main: vpp died\n"
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect_lock
      expect_download
      expect_installed(vpp.startup_conf(2, [46, 94]), vpp.unit("25.08", 2, [46, 94]))
      expect_config_write
      stub_commands(daemon_reload => "", probe => "", journal_command => journal)
      expect(vpp).to receive(:sleep).with(1).exactly(described_class::CLI_TRIES).times
      expect(FileUtils).not_to receive(:rm_f)
      expect(vpp).not_to receive(:_run_command).with(*disable_command)
      expect(Dir).not_to receive(:children)
      expect(Dir).not_to receive(:glob)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        RuntimeError, "VPP did not answer on #{described_class::CLI_SOCK}\n#{journal}",
      )
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        *([probe] * described_class::CLI_TRIES),
        journal_command,
      ])
    end

    it "removes the service when a worker lands on the wrong cpu" do
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false, true)
      expect_lock
      expect_download
      expect_installed(:missing, :missing)
      expect_config_write
      stub_commands(probe => "vpp v26.10-release built by root\n", pid_command => "1234\n")
      expect(File).to receive(:read).with("/proc/1234/status")
        .and_return("HugetlbPages:\t       0 kB\nVmRSS:\t    1024 kB\n")
      expect_worker_threads(100 => ["vpp_main", nil], 101 => ["vpp_wk_0", "46"], 102 => ["vpp_wk_1", "0-95"])
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(FileUtils).not_to receive(:rm_rf)
      expect(Dir).not_to receive(:children)

      expect { vpp.install(version, url, sha256, 2, [46, 94]) }.to raise_error(
        described_class::ResourceViolation, "VPP workers are allowed on cpus 0-95,46, expected 46,94",
      )
      expect(calls).to eq([
        :lock,
        :mkdir_root,
        :curl,
        :mkdir_staging,
        tar_command,
        sync_command,
        :rename,
        :mkdir_conf,
        :conf,
        :unit,
        daemon_reload,
        enable_command,
        restart_command,
        probe,
        pid_command,
        :workers,
        disable_command,
        :rm_unit,
        daemon_reload,
      ])
    end

    [
      ["../x", 2, [46], 'invalid VPP version "../x"'],
      [nil, 2, [46], "invalid VPP version nil"],
      ["26.10", "2", [46], 'invalid main cpu "2"'],
      ["26.10", -1, [46], "invalid main cpu -1"],
      ["26.10", nil, [46], "invalid main cpu nil"],
      ["26.10", 2, nil, "invalid worker cpus nil"],
      ["26.10", 2, [], "invalid worker cpus []"],
      ["26.10", 2, ["46"], 'invalid worker cpus ["46"]'],
      ["26.10", 2, [-1], "invalid worker cpus [-1]"],
      ["26.10", 2, [2], "invalid worker cpus [2]"],
    ].each do |bad_version, bad_cpu, bad_workers, message|
      it "rejects version #{bad_version.inspect}, main cpu #{bad_cpu.inspect}, worker cpus #{bad_workers.inspect} before taking the lock" do
        expect(File).not_to receive(:open)

        expect { vpp.install(bad_version, url, sha256, bad_cpu, bad_workers) }.to raise_error(RuntimeError, message)
      end
    end
  end

  describe "#uninstall" do
    it "disables the unit and removes the config and install root under the lock" do
      expect_lock
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect(vpp).to receive(:_run_command).with(*disable_command) { calls << :disable }
      expect(FileUtils).to receive(:rm_f).with(described_class::UNIT_PATH) { calls << :rm_unit }
      expect(vpp).to receive(:_run_command).with(*daemon_reload) { calls << :reload }
      expect(FileUtils).to receive(:rm_rf).with(described_class::CONF_DIR) { calls << :rm_conf }
      expect(FileUtils).to receive(:rm_rf).with(described_class::ROOT) { calls << :rm_root }

      vpp.uninstall
      expect(calls).to eq([:lock, :disable, :rm_unit, :reload, :rm_conf, :rm_root])
    end

    it "removes the config and install root when no unit is installed" do
      expect_lock
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(vpp).not_to receive(:_run_command)
      expect(FileUtils).not_to receive(:rm_f)
      expect(FileUtils).to receive(:rm_rf).with(described_class::CONF_DIR) { calls << :rm_conf }
      expect(FileUtils).to receive(:rm_rf).with(described_class::ROOT) { calls << :rm_root }

      vpp.uninstall
      expect(calls).to eq([:lock, :rm_conf, :rm_root])
    end
  end

  describe "#with_lock" do
    it "takes the host-wide lock while it yields" do
      expect(File).to receive(:open).with(described_class::LOCK_PATH, File::RDWR | File::CREAT).and_yield(lock)
      expect(lock).to receive(:flock).with(File::LOCK_EX)

      expect { |b| vpp.with_lock(&b) }.to yield_control
    end
  end
end

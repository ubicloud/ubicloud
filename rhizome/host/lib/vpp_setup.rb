# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "../../common/lib/arch"
require "fileutils"
require "tmpdir"

class VppSetup
  class ResourceViolation < RuntimeError; end

  ROOT = "/opt/vpp"
  CONF_DIR = "/etc/ubicloud-vpp"
  CONF_PATH = "/etc/ubicloud-vpp/startup.conf"
  SERVICE = "ubicloud-vpp.service"
  UNIT_PATH = "/etc/systemd/system/ubicloud-vpp.service"
  CLI_SOCK = "/run/vpp/cli.sock"
  LOCK_PATH = "/run/lock/ubicloud-vpp.lock"
  CLI_TRIES = 20
  PROBE_TIMEOUT = 2
  MAX_RSS_KB = 204800
  VERSION_RE = /\A[0-9A-Za-z][0-9A-Za-z.+~-]*\z/

  def dir(version)
    File.join(ROOT, version)
  end

  def bin(version)
    File.join(dir(version), "usr/bin/vpp")
  end

  def vppctl(version)
    File.join(dir(version), "usr/bin/vppctl")
  end

  def lib_dir(version)
    File.join(dir(version), "usr/lib", Arch.render(x64: "x86_64-linux-gnu", arm64: "aarch64-linux-gnu"))
  end

  def with_lock
    File.open(LOCK_PATH, File::RDWR | File::CREAT) do |f|
      f.flock(File::LOCK_EX)
      yield
    end
  end

  def startup_conf(main_core)
    <<~CONF
      unix {
        nodaemon
        cli-listen #{CLI_SOCK}
        poll-sleep-usec 1000
      }
      cpu {
        main-core #{main_core}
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

  def unit(version, main_core)
    <<~UNIT
      [Unit]
      Description=VPP dataplane
      After=network.target

      [Service]
      Type=simple
      RuntimeDirectory=vpp
      Environment=LD_LIBRARY_PATH=#{lib_dir(version)}
      ExecStart=#{bin(version)} -c #{CONF_PATH}
      CPUAffinity=#{main_core}
      Restart=on-failure
      RestartSec=5

      [Install]
      WantedBy=multi-user.target
    UNIT
  end

  def download(version, url, sha256)
    return if File.exist?(dir(version))

    FileUtils.mkdir_p(ROOT)
    Dir.mktmpdir("download", ROOT) do |tmp|
      tarball = File.join(tmp, "vpp.tar.gz")
      digest = curl_file(url, tarball)
      fail "Downloaded nothing from the VPP package URL" if File.zero?(tarball)
      fail "Invalid SHA-256 digest" unless digest == sha256
      staging = File.join(tmp, "root")
      FileUtils.mkdir(staging)
      r "tar", "-xzf", tarball, "-C", staging, "--no-same-owner"
      r "sync", "-f", staging
      File.rename(staging, dir(version))
    end
  end

  def installed(path)
    File.read(path)
  rescue Errno::ENOENT
    nil
  end

  def write_config(version, main_core)
    conf = startup_conf(main_core)
    unit_text = unit(version, main_core)
    current_conf = installed(CONF_PATH)
    current_unit = installed(UNIT_PATH)
    return false if current_conf == conf && current_unit == unit_text

    FileUtils.mkdir_p(CONF_DIR)
    File.write(CONF_PATH, conf)
    File.write(UNIT_PATH, unit_text)
    r "systemctl", "daemon-reload"
    true
  end

  def remove_old_versions(version)
    Dir.children(ROOT).each do |entry|
      FileUtils.rm_rf(File.join(ROOT, entry)) unless entry == version
    end
  end

  def cli_ready?(version)
    output = r("timeout", PROBE_TIMEOUT.to_s, "env", "LD_LIBRARY_PATH=#{lib_dir(version)}", vppctl(version), "-s", CLI_SOCK, "show", "version")
    output.start_with?("vpp v")
  rescue CommandFail
    false
  end

  def wait_cli(version)
    CLI_TRIES.times do
      return if cli_ready?(version)

      sleep 1
    end
    fail "VPP did not answer on #{CLI_SOCK}\n" + r("journalctl", "-u", SERVICE, "-n", "20", "--no-pager")
  end

  def check_footprint
    pid = r("systemctl", "show", "-p", "MainPID", "--value", SERVICE).strip
    status = File.read("/proc/#{pid}/status")
    unless status[/^HugetlbPages:\s+(\d+) kB$/, 1] == "0"
      fail ResourceViolation, "VPP holds hugepages, which belong to the VMs"
    end

    rss = status[/^VmRSS:\s+(\d+) kB$/, 1].to_i
    if rss > MAX_RSS_KB
      fail ResourceViolation, "VPP uses #{rss} kB of memory, more than #{MAX_RSS_KB} kB"
    end
  end

  def verify(version)
    wait_cli(version)
    check_footprint
  end

  def remove_service
    return unless File.exist?(UNIT_PATH)

    r "systemctl", "disable", "--now", SERVICE
    FileUtils.rm_f(UNIT_PATH)
    r "systemctl", "daemon-reload"
  end

  def uninstall
    with_lock do
      remove_service
      FileUtils.rm_rf(CONF_DIR)
      FileUtils.rm_rf(ROOT)
    end
  end

  def install(version, url, sha256, main_core)
    fail "invalid VPP version #{version.inspect}" unless version.is_a?(String) && VERSION_RE.match?(version)
    fail "invalid main core #{main_core.inspect}" unless main_core.is_a?(Integer) && main_core >= 0

    with_lock do
      fresh = !File.exist?(UNIT_PATH)
      download(version, url, sha256)
      started = false
      begin
        changed = write_config(version, main_core)
        r "systemctl", "enable", SERVICE
        r "systemctl", changed ? "restart" : "start", SERVICE
        started = true
        verify(version)
      rescue => ex
        if fresh || ex.is_a?(ResourceViolation)
          remove_service
        elsif !started
          FileUtils.rm_f(CONF_PATH)
        end
        raise
      end
      remove_old_versions(version)
    end
  end
end

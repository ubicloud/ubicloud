# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "../../common/lib/arch"
require "fileutils"

# Refuses kernel TLS to every process on the host, as the mitigation for
# CVE-2026-145930 ("Dirty Wrap") until the host runs a fixed kernel.
# The eBPF program and its loader are the ktls-guard binary from
# ubicloud/ktls-guard; this class installs the release that VERSION pins
# and the unit that applies it at boot.
#
# The guard is on for a host while ktls-guard.service is enabled. Its
# start applies the guard, which self-tests before it reports success,
# and its stop detaches it.
class KtlsGuardSetup
  VERSION = "0.1.0"

  # From checksums.txt of the ktls-guard release. The build is
  # reproducible, so these digests can be checked by building the tag.
  PACKAGE_SHA256 = Arch.render(
    x64: "4127e2de5666521a982739e9e97ac11e5623c5e7bfd8a4be0b0579e8e917f58d",
    arm64: "8770c8727e833b191dde62cbd24a85b39f441e5fcb3881736198988573727b20",
  )

  # An Ubuntu kernel is identified by /proc/version_signature, which
  # holds its full package version and upload number:
  #
  #   Ubuntu 6.8.0-160.161-generic 6.8.12
  #   Ubuntu 6.8.0-160.161~22.04.1-generic 6.8.12 (HWE on 22.04)
  #
  # Respins keep the ABI (160, in the above example) and change the
  # upload number (161), so only the full version tells them apart.
  #
  # Debian kernels have no such file. Their uname -r starts with the
  # upstream version:
  #
  #   6.12.122+deb13-amd64
  #   6.12.90+deb13.1-amd64 (a respin)
  #
  # Any other kernel counts as not fixed, so the host gets the guard.

  # The first fixed upstream version for each Debian release.
  FIXED_DEBIAN = {"deb13" => [6, 12, 122]}.freeze

  # The first fixed [ABI, upload] for each Ubuntu base version, e.g.
  # "6.8.0" => [160, 161] for 6.8.0-160.161. Empty, as Ubuntu has no
  # fixed kernel yet.
  FIXED_UBUNTU = {}.freeze

  UNIT_PATH = "/etc/systemd/system/ktls-guard.service"
  LOCK_PATH = "/run/lock/ktls-guard.lock"

  def install_dir
    "/opt/ktls-guard-#{VERSION}"
  end

  def bin
    File.join(install_dir, "ktls-guard")
  end

  def package_url
    arch = Arch.render(x64: "x86_64", arm64: "arm64")
    "https://github.com/ubicloud/ktls-guard/releases/download/v#{VERSION}/ktls-guard_Linux_#{arch}.tar.gz"
  end

  # Restarting runs apply against the binary of the ktls-guard VERSION.
  # Apply keeps the old link attached until the new one passes its
  # self-test, so a reinstall leaves no gap, and a failed one leaves the old guard.
  #
  # On a fixed kernel, install changes nothing. It reports whether a
  # guard from before the reboot is still installed, for uninstall to
  # remove.
  def install
    kernel = version_signature || r("uname -r").strip
    if kernel_fixed?(kernel)
      still = ", still installed" if File.exist?(UNIT_PATH)
      return "not needed#{still}: kernel #{kernel} has the fix"
    end

    with_lock do
      download_binary
      write_unit
      r "systemctl daemon-reload"
      r "systemctl enable ktls-guard.service"
      r "systemctl restart ktls-guard.service"
    end
    "installed"
  end

  # The Ubuntu version signature, or nil on a kernel without one.
  def version_signature
    File.read("/proc/version_signature").strip
  rescue Errno::ENOENT
    nil
  end

  # kernel is an Ubuntu version signature or a Debian uname -r, in the
  # forms shown for FIXED_UBUNTU and FIXED_DEBIAN.
  def kernel_fixed?(kernel)
    if (m = /\AUbuntu (\d+\.\d+\.\d+)-(\d+)\.(\d+)(?:~[\d.]+)?-generic /.match(kernel))
      fixed = FIXED_UBUNTU[m[1]]
      !!fixed && ([m[2], m[3]].map(&:to_i) <=> fixed) >= 0
    elsif (m = /\A(\d+)\.(\d+)\.(\d+)\+(deb\d+)[-.+]/.match(kernel))
      fixed = FIXED_DEBIAN[m[4]]
      !!fixed && ([m[1], m[2], m[3]].map(&:to_i) <=> fixed) >= 0
    else
      false
    end
  end

  # Stopping the unit detaches the guard. The detach after it covers a
  # guard attached without the unit. It runs only with this version's
  # binary, because an old binary fails on a command it does not know.
  def uninstall
    with_lock do
      if File.exist?(UNIT_PATH)
        r "systemctl disable --now ktls-guard.service"
        FileUtils.rm_f(UNIT_PATH)
        r "systemctl daemon-reload"
      end
      r bin, "detach" if File.exist?(bin)
      FileUtils.rm_rf(install_dir)
    end
  end

  def with_lock
    File.open(LOCK_PATH, File::RDWR | File::CREAT) do |f|
      f.flock(File::LOCK_EX)
      yield
    end
  end

  # The unit runs bin from VERSION on every boot, so a truncated file left
  # at that path by an interrupted run must never be there.
  def download_binary
    return if File.exist?(bin)

    FileUtils.mkdir_p(install_dir)
    tarball = File.join(install_dir, "ktls-guard.tar.gz")
    safe_write_to_file(tarball) do |f|
      unless curl_file(package_url, f.path) == PACKAGE_SHA256
        fail "Invalid SHA-256 digest"
      end
    end
    safe_write_to_file(bin) do |f|
      r "tar -xzOf :tarball ktls-guard > :path", tarball: tarball, path: f.path
      FileUtils.chmod("a+x", f.path)
    end
    FileUtils.rm_f(tarball)
  end

  # The unit starts early, before the services that run untrusted code,
  # and needs only the binary on the local disk and bpffs, which systemd
  # mounts itself before it starts any unit. It is wanted by
  # sysinit.target, but it does not hold up the boot if it fails. A
  # failed unit shows on the host, and a reinstall retries it.
  def write_unit
    safe_write_to_file(UNIT_PATH, <<UNIT)
[Unit]
Description=Refuse kernel TLS to local processes (CVE-2026-145930)
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=2min
ExecStart=#{bin} apply
ExecStop=#{bin} detach

[Install]
WantedBy=sysinit.target
UNIT
  end
end

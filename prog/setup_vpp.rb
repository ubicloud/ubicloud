# frozen_string_literal: true

require "json"

# Install or uninstall VPP, and record the outcome in vm_host.vpp_version.
#
# Runs in the host's strand, so failures page rather than raise: a
# retried failure would block the host's other work.
class Prog::SetupVpp < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :enable

  VERSION = "26.10-release"
  SHA256 = {
    ["ubuntu-24.04", "x64"] => "3fb2e6a3817824f9825766de0eaa38c48af71331832ad993f18425e23b2d5f7a",
  }.freeze

  def self.package_key(os_version, arch)
    "vpp-#{os_version}-#{arch}-#{VERSION}.tar.gz"
  end

  label def start
    register_deadline(nil, 10 * 60, message: "finish setting up vpp")
    action = enable ? "install" : "uninstall"

    begin
      if enable
        install
      else
        sshable.cmd("sudo host/bin/setup-vpp uninstall")
      end
    rescue Sshable::SshError => ex
      stderr = ex.stderr.to_s
      stderr = ex.message if stderr.empty?
      give_up(action, stderr)
    end

    vm_host.update(vpp_version: enable ? VERSION : nil)
    Page.from_tag_parts("VppSetupFailed", vm_host.ubid)&.incr_resolve
    pop(enable ? "vpp installed" : "vpp uninstalled")
  end

  def install
    os_version = vm_host.os_version
    arch = vm_host.arch
    sha256 = SHA256[[os_version, arch]]
    give_up("install", "no VPP #{VERSION} package for #{os_version} #{arch}") unless sha256

    main_core = vm_host.cpus_dataset.where(io: true).min(:cpu_number)
    url = Prog::DownloadBootImage.r2_signed_url(self.class.package_key(os_version, arch))
    sshable.cmd(
      "sudo host/bin/setup-vpp install",
      stdin: JSON.generate({version: VERSION, url:, sha256:, main_core:}),
    )
  end

  def give_up(action, detail)
    detail = detail.byteslice(-Util::STDERR_LOG_TAIL..) if detail.bytesize > Util::STDERR_LOG_TAIL
    detail = detail.scrub("")
    Prog::PageNexus.assemble("#{vm_host.ubid} could not #{action} VPP",
      ["VppSetupFailed", vm_host.ubid], vm_host.ubid, resource_id: vm_host.id,
      extra_data: {"stderr" => detail})
    pop "vpp #{action} failed"
  end
end

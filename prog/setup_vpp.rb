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
  TRAFFIC_VERSIONS = [].freeze

  def self.package_key(os_version, arch)
    "vpp-#{os_version}-#{arch}-#{VERSION}.tar.gz"
  end

  label def start
    register_deadline(nil, 10 * 60, message: "finish setting up vpp")
    hop_reserve_cpus if enable
    hop_prepare_uninstall
  end

  # The reservation is DB only, so the host lock is not held across the SSH call.
  label def reserve_cpus
    os_version = vm_host.os_version
    arch = vm_host.arch
    sha256 = SHA256[[os_version, arch]]
    give_up("install", "no VPP #{VERSION} package for #{os_version} #{arch}") unless sha256
    unless vm_host.accepts_slices
      give_up("install", "host does not accept slices, so its VMs cannot be kept off the VPP cpus")
    end

    vm_host.lock!(:no_key_update)
    if vm_host.cpus_dataset.where(vpp: true).empty?
      unless vm_host.used_cores < vm_host.total_cores && reserve_core > 0
        give_up("install", "no free core for the VPP workers")
      end
      vm_host.update(used_cores: vm_host.used_cores + 1)
    end
    hop_install
  end

  label def install
    os_version = vm_host.os_version
    arch = vm_host.arch
    sha256 = SHA256[[os_version, arch]]
    main_cpu = vm_host.cpus_dataset.where(io: true).min(:cpu_number)
    worker_cpus = vm_host.cpus_dataset.where(vpp: true).select_order_map(:cpu_number)
    url = Prog::DownloadBootImage.r2_signed_url(self.class.package_key(os_version, arch))

    begin
      sshable.cmd(
        "sudo host/bin/setup-vpp install",
        stdin: JSON.generate({version: VERSION, url:, sha256:, main_cpu:, worker_cpus:}),
      )
    rescue Sshable::SshError => ex
      vm_host.update(vpp_version: nil)
      stderr = ex.stderr.to_s
      stderr = ex.message if stderr.empty?
      give_up("install", stderr)
    end

    vm_host.update(vpp_version: VERSION)
    Page.from_tag_parts("VppSetupFailed", vm_host.ubid)&.incr_resolve
    pop "vpp installed"
  end

  # DB only: the version is withdrawn before the host changes.
  label def prepare_uninstall
    vm_host.lock!(:no_key_update)
    location = vm_host.location.lock!(:share)
    give_up("uninstall", "#{location.name} has VPP subnets enabled") if location.vpp_subnets
    unless Nic.where(vm_id: vm_host.vms_dataset.select(:id), private_subnet_id: PrivateSubnet.where(vpp: true).select(:id)).empty?
      give_up("uninstall", "host runs VMs in VPP subnets")
    end
    vm_host.update(vpp_version: nil)
    hop_uninstall
  end

  label def uninstall
    begin
      sshable.cmd("sudo host/bin/setup-vpp uninstall")
    rescue Sshable::SshError => ex
      stderr = ex.stderr.to_s
      stderr = ex.message if stderr.empty?
      give_up("uninstall", stderr)
    end

    released = vm_host.cpus_dataset.where(vpp: true).update(vpp: false)
    vm_host.this.update(used_cores: Sequel[:used_cores] - 1) if released > 0
    Page.from_tag_parts("VppSetupFailed", vm_host.ubid)&.incr_resolve
    pop "vpp uninstalled"
  end

  def reserve_core
    cpus = vm_host.cpus_dataset
    core = cpus.exclude(core_number: nil).group(:core_number)
      .having { bool_and(~io & (vm_host_slice_id =~ nil)) }
      .reverse(:core_number).limit(1).select(:core_number)
    cpus.where(core_number: core).update(vpp: true)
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

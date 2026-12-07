# frozen_string_literal: true

require_relative "../../lib/util"

class Prog::Test::HetznerServer < Prog::Test::Base
  semaphore :verify_cleanup_and_destroy
  frame_reader :server_id, :setup_host?, :default_boot_images, :provider_name
  frame_accessor :hostname, :vm_host_id, :available_storage_gib

  def self.assemble(vm_host_id: nil, default_boot_images: [])
    frame = if vm_host_id
      vm_host = VmHost[vm_host_id]
      {
        "vm_host_id" => vm_host.id,
        "server_id" => vm_host.provider.server_identifier,
        "hostname" => vm_host.sshable.host,
        "setup_host?" => false,
        "default_boot_images" => default_boot_images,
        "provider_name" => vm_host.provider_name,
      }
    else
      {
        "server_id" => Config.e2e_hetzner_server_id,
        "setup_host?" => true,
        "default_boot_images" => default_boot_images,
        "provider_name" => HostProvider::HETZNER_PROVIDER_NAME,
      }
    end

    if frame["server_id"].nil? || frame["server_id"].empty?
      fail "E2E_HETZNER_SERVER_ID must be a nonempty string"
    end

    Strand.create(
      prog: "Test::HetznerServer",
      label: "start",
      stack: [frame],
    )
  end

  label def start
    hop_wait_setup_host unless setup_host?
    hop_fetch_hostname
  end

  label def fetch_hostname
    self.hostname = hetzner_api.get_main_ip4

    hop_enable_rescue
  end

  label def enable_rescue
    hetzner_api.enable_rescue
    hetzner_api.hardware_reset

    hop_wait_rescue
  end

  label def wait_rescue
    begin
      Util.rootish_ssh(hostname, "root", [Config.hetzner_ssh_private_key], '[ "$(hostname)" = "rescue" ]')
    rescue
      nap 5
    end

    hop_setup_host
  end

  label def setup_host
    vm_host = Prog::Vm::HostNexus.assemble(
      hostname,
      provider_name: HostProvider::HETZNER_PROVIDER_NAME,
      server_identifier: server_id,
      default_boot_images:,
      install_os: true,
    ).subject
    # InstallOs installs Ubuntu 24.04. Test the last custom kernel for it.
    if (version = Prog::Vm::HostNexus::CUSTOM_KERNELS.keys.filter_map { |os_version, _, version| version if os_version == "ubuntu-24.04" }.last)
      Prog::Vm::HostNexus.set_custom_kernel_version(vm_host.id, version)
    end
    self.vm_host_id = vm_host.id

    hop_wait_setup_host
  end

  label def wait_setup_host
    unless vm_host.strand.label == "wait"
      Clog.emit(vm_host.sshable.cmd("ls -lah /var/storage/images").strip.tr("\n", "\t")) if vm_host.strand.label == "wait_download_boot_images"
      nap 15
    end
    self.available_storage_gib = vm_host.available_storage_gib + vm_host.boot_images.sum(&:size_gib)

    hop_verify_encrypted_swap
  end

  label def verify_encrypted_swap
    sshable = vm_host.sshable
    swap_device = sshable.cmd("sudo swapon --show=NAME --noheadings").strip
    fail_test "swap is not on a dm-crypt device: #{swap_device}" unless swap_device.start_with?("/dev/dm-")
    hop_verify_custom_kernel
  end

  label def verify_custom_kernel
    if setup_host? && (version = Prog::Vm::HostNexus.custom_kernel_version(vm_host_id))
      signature = vm_host.sshable.cmd("cat /proc/version_signature").strip
      fail_test "host does not run the custom kernel #{version}: #{signature}" unless signature.include?("#{version}-generic")
    end

    hop_wait
  end

  label def wait
    when_verify_cleanup_and_destroy_set? do
      hop_verify_cleanup
    end

    nap 15
  end

  label def verify_cleanup
    # not all tests will wait for cleanup, so we need to wait here until the
    # cleanup is done
    nap 15 unless vm_host.vms.empty?

    hop_verify_vm_dir_purged
  end

  label def verify_vm_dir_purged
    sshable = vm_host.sshable
    vm_dir_content = sshable.cmd("sudo ls -1 /vm").split("\n")
    fail_test "VM directory not empty: #{vm_dir_content}" unless vm_dir_content.empty?
    hop_verify_storage_files_purged
  end

  label def verify_storage_files_purged
    sshable = vm_host.sshable

    vm_disks = sshable.cmd("sudo ls -1 /var/storage").split("\n").reject { ["vhost", "images", "devices"].include? it }
    fail_test "VM disks not empty: #{vm_disks}" unless vm_disks.empty?

    vhost_dir_content = sshable.cmd("sudo ls -1 /var/storage/vhost").split("\n")
    fail_test "vhost directory not empty: #{vhost_dir_content}" unless vhost_dir_content.empty?
    hop_verify_slices_purged
  end

  label def verify_slices_purged
    # A VM host slice is named "<family>_<vm inhost_name>" and writes its systemd
    # unit to /etc/systemd/system/<name>.slice; SliceSetup#purge removes it on
    # teardown. The "_vm" segment (the ubid-derived inhost_name) marks a slice as
    # ours, so we ignore any unrelated slice units. Once all VMs are destroyed,
    # none of ours should remain.
    leftover_slices = vm_host.sshable.cmd("sudo ls -1 /etc/systemd/system").split("\n").select { it.end_with?(".slice") && it.include?("_vm") }
    fail_test "VM host slices not purged: #{leftover_slices}" unless leftover_slices.empty?
    hop_verify_resources_reclaimed
  end

  label def verify_resources_reclaimed
    reserved_cores = vm_host.cpus.count { it.io || it.vpp } * vm_host.total_cores / vm_host.total_cpus
    fail_test "used_cores is expected to be #{reserved_cores}, actual: #{vm_host.used_cores}" unless vm_host.used_cores == reserved_cores
    fail_test "used_hugepages_1g is expected to be zero, actual: #{vm_host.used_hugepages_1g}" unless vm_host.used_hugepages_1g.zero?
    reclaimed_storage_gib = vm_host.available_storage_gib + vm_host.boot_images.sum(&:size_gib)
    fail_test "available_storage_gib was not reclaimed as expected: #{available_storage_gib}, actual: #{reclaimed_storage_gib}" unless available_storage_gib == reclaimed_storage_gib

    hop_destroy_vm_host
  end

  label def destroy_vm_host
    # don't destroy the vm_host if we didn't set it up.
    hop_finish unless setup_host?

    vm_host.incr_destroy

    hop_wait_vm_host_destroyed
  end

  label def wait_vm_host_destroyed
    if vm_host
      Clog.emit("Waiting vm host to be destroyed")
      nap 10
    end

    hop_finish
  end

  label def finish
    pop "HetznerServer tests finished!"
  end

  label def failed
    nap 15
  end

  def hetzner_api
    @hetzner_api ||= Hosting::HetznerApis.new(
      HostProvider.new do |hp|
        hp.server_identifier = server_id
        hp.provider_name = HostProvider::HETZNER_PROVIDER_NAME
        hp.id = vm_host_id
      end,
    )
  end

  def vm_host
    @vm_host ||= VmHost[vm_host_id]
  end
end

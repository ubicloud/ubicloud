# frozen_string_literal: true

class Prog::Vm::HostNexus < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :custom_kernel_version, :install_os
  frame_accessor :accepting_before_patch, :hardware_reset_after_reboot, :vhost_block_backend_version, :default_boot_images,
    :clock_source_reboots, :allocation_state_before_clock_source_reboot

  MAX_CLOCK_SOURCE_REBOOTS = 2

  # Kernels from https://github.com/ubicloud/ubuntu-kernel-build, with the
  # SHA-256 digest of the tarball in the R2 images bucket.
  CUSTOM_KERNELS = {
    ["ubuntu-24.04", "x64", "6.8.0-151.151+ubi1"] => "829c338f147934268716946a81e256d2910aff6e017f589c063fed54170ce534",
  }.freeze

  def self.assemble(sshable_hostname, location_id: Location::HETZNER_FSN1_ID, family: "standard", net6: nil, ndp_needed: false, ipv6_disabled: false, provider_name: nil, server_identifier: nil, vhost_block_backend_version: Config.vhost_block_backend_version, default_boot_images: [], install_os: false, id: VmHost.generate_uuid, set_server_name: true, ipv4_subnets: [].freeze, custom_kernel_version: nil)
    DB.transaction do
      unless Location[location_id]
        raise "No existing Location"
      end

      Sshable.create_with_id(id, host: sshable_hostname)
      vmh = VmHost.create_with_id(id, location_id:, family:, net6:, ndp_needed:, ipv6_disabled:)

      if provider_name
        HostProvider.create do |hp|
          hp.id = id
          hp.provider_name = provider_name
          hp.server_identifier = server_identifier
        end
      end

      if HostProvider::API_PROVIDER_NAMES.include?(provider_name)
        # Renaming here fails the assemble for an unknown server identifier.
        # Avoid overriding custom server names for development hosts.
        vmh.set_server_name if set_server_name && !Config.development?
      else
        Address.create_with_id(id, cidr: sshable_hostname, routed_to_host_id: id)
        AssignedHostAddress.create(ip: sshable_hostname, address_id: id, host_id: id)
      end

      # For providers without an API to pull the IPv4 subnets routed to the host.
      ipv4_subnets.each do |cidr|
        Address.create(cidr:, routed_to_host_id: id).populate_ipv4_addresses
      end

      frame = {"vhost_block_backend_version" => vhost_block_backend_version, "default_boot_images" => default_boot_images, "install_os" => install_os}
      frame["custom_kernel_version"] = custom_kernel_version if custom_kernel_version
      Strand.create_with_id(vmh, prog: "Vm::HostNexus", label: "start", stack: [frame])
    end
  end

  label def start
    hop_create_addresses if vm_host.provider_api?
    hop_install_host_os if install_os

    hop_setup_ssh_keys
  end

  label def create_addresses
    register_deadline("setup_ssh_keys", 10 * 60, message: "create addresses and pull server info")
    vm_host.create_addresses
    hop_pull_server_info
  end

  label def pull_server_info
    vm_host.set_data_center
    vm_host.create_inventory unless vm_host.inventory
    hop_install_host_os if install_os

    hop_setup_ssh_keys
  end

  label def install_host_os
    hop_setup_ssh_keys unless vm_host.provider_name == HostProvider::HETZNER_PROVIDER_NAME

    register_deadline("setup_ssh_keys", 2 * 60 * 60, allow_extension: true, message: "finish installing operating system")
    new_frame = if install_os.is_a?(String)
      {"os_image_filename" => install_os}
    else
      {}
    end
    hop_push(:setup_ssh_keys, Prog::Hetzner::InstallOs, new_frame:)
  end

  label def setup_ssh_keys
    # Generate a new SSH key if one is not set.
    sshable.update(raw_private_key_1: SshKey.generate.keypair) unless sshable.raw_private_key_1

    if (root_key = Config.hetzner_ssh_private_key)
      public_keys = sshable.keys.first.public_key
      public_keys += "\n#{Config.operator_ssh_public_keys}" if Config.operator_ssh_public_keys

      Util.rootish_ssh(sshable.host, "root", [root_key], "echo :public_keys > ~/.ssh/authorized_keys", passphrase: Config.hetzner_ssh_private_key_passphrase, public_keys:)
    end

    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    register_deadline("download_boot_images", 10 * 60, message: "finish setup")
    hop_push :check_ip_reachability, Prog::BootstrapRhizome, new_frame: {"target_folder" => "host"}
  end

  label def check_ip_reachability
    hop_push :prep, Prog::CheckIpReachability
  end

  label def prep
    bud Prog::Vm::PrepHost
    bud Prog::LearnNetwork
    bud Prog::LearnMemory
    bud Prog::LearnOs
    bud Prog::LearnCpu
    bud Prog::LearnStorage, {"format_storage" => install_os}
    bud Prog::LearnPci
    bud Prog::InstallDnsmasq
    bud Prog::SetupSysstat
    bud Prog::SetupStorageTrim
    bud Prog::SetupLogLimits
    bud Prog::SetupNftables
    bud Prog::SetupNdpProxy if vm_host.ndp_needed
    bud Prog::SetupNodeExporter
    bud Prog::SetupCsumGuard, {"enable" => true}
    bud Prog::SetupKtlsGuard, {"enable" => true}
    hop_wait_prep
  end

  def os_supports_slices?(os_version)
    os_version != "ubuntu-22.04"
  end

  label def wait_prep
    reaper = lambda do |st|
      case st.prog
      when "LearnOs"
        os_version = st.exitval.fetch("os_version")
        vm_host.update(os_version:, accepts_slices: os_supports_slices?(os_version))
      when "LearnMemory"
        mem_gib = st.exitval.fetch("mem_gib")
        vm_host.update(total_mem_gib: mem_gib)
      when "LearnCpu"
        arch = st.exitval.fetch("arch")
        total_cores = st.exitval.fetch("total_cores")
        total_cpus = st.exitval.fetch("total_cpus")
        cpu_numa_nodes = st.exitval.fetch("cpu_numa_nodes")
        cpu_cores = st.exitval.fetch("cpu_cores")
        kwargs = {
          arch:,
          total_sockets: st.exitval.fetch("total_sockets"),
          total_dies: st.exitval.fetch("total_dies"),
          total_cores:,
          total_cpus:,
        }
        vm_host.update(**kwargs)
        io_cores = vm_host.io_cpu_count * total_cores / total_cpus
        cpu_rows = (0..total_cpus - 1).map do |cpu|
          [vm_host.id, cpu, cpu_cores[cpu] < io_cores, cpu_numa_nodes[cpu], cpu_cores[cpu]]
        end
        VmHostCpu.import([:vm_host_id, :cpu_number, :io, :numa_node, :core_number], cpu_rows)
        vm_host.update(used_cores: io_cores)
      end
    end

    reap(:setup_veth_gro, reaper:)
  end

  label def setup_veth_gro
    hop_push :setup_hugepages, Prog::SetupVethGro, new_frame: {"enable" => true}
  end

  label def setup_hugepages
    hop_push :setup_storage_backend, Prog::SetupHugepages
  end

  label def setup_storage_backend
    Prog::Storage::SetupVhostBlockBackend.assemble(vm_host.id, vhost_block_backend_version, parent_id: strand.id)
    hop_wait_storage_backend
  end

  label def wait_storage_backend
    reap(:download_boot_images)
  end

  label def download_boot_images
    register_deadline("prep_reboot", 4 * 60 * 60, message: "finish downloading boot images")
    default_boot_images.each { |image_name|
      bud Prog::DownloadBootImage, {
        "image_name" => image_name,
      }
    }

    hop_wait_download_boot_images
  end

  label def wait_download_boot_images
    reap(:patch)
  end

  label def prep_reboot
    register_deadline("wait", 15 * 60, message: "finish rebooting")
    boot_id = get_boot_id
    vm_host.update(last_boot_id: boot_id)

    vm_host.active_vms_dataset.update(display_state: "rebooting")

    decr_reboot

    hop_reboot
  end

  label def reboot
    when_hardware_reset_set? do
      hop_prep_hardware_reset
    end

    unless sshable.available?
      if !hardware_reset_after_reboot && Time.now - Time.new(frame["last_label_changed_at"]) > 10 * 60 &&
          vm_host.provider_api? && vm_host.allocation_state == "draining" && vm_host.vms_dataset.empty?
        Clog.emit("Hardware reset after failed reboot", {hardware_reset_after_failed_reboot: {vm_host: vm_host.ubid}})
        self.hardware_reset_after_reboot = true
        hop_prep_hardware_reset
      end

      nap 30
    end

    last_boot_id = vm_host.last_boot_id
    new_boot_id = sshable.cmd("sudo host/bin/reboot-host :last_boot_id", last_boot_id:).strip

    # If we didn't get a valid new boot id, nap. This can happen if reboot-host
    # issues a reboot and returns without closing the ssh connection.
    nap 30 if new_boot_id.length == 0

    vm_host.update(last_boot_id: new_boot_id)
    delete_from_stack("hardware_reset_after_reboot")
    hop_recover_clock_source if clock_source_reboots
    hop_verify_hugepages
  end

  label def recover_clock_source
    hop_verify_hugepages if vm_host.check_clock_source(sshable.connect)
    hop_unavailable if clock_source_reboots.to_i >= MAX_CLOCK_SOURCE_REBOOTS

    Clog.emit("Rebooting host to recover clock source", {clock_source_reboot: {vm_host: vm_host.ubid}})
    self.allocation_state_before_clock_source_reboot ||= vm_host.allocation_state
    self.clock_source_reboots = clock_source_reboots.to_i + 1
    vm_host.update(allocation_state: "draining")
    destroy_runners_and_pool_vms

    delete_from_stack("deadline_notified")
    register_deadline("prep_reboot", 3 * 60 * 60, message: "destroy runners before clock source reboot")
    hop_prep_graceful_reboot
  end

  label def prep_hardware_reset
    register_deadline("wait", 20 * 60, message: "finish hardware reset", allow_extension: true)
    vm_host.active_vms_dataset.update(display_state: "rebooting")
    decr_hardware_reset
    hop_hardware_reset
  end

  # Cuts power to a Server and starts it again. This forcefully stops it
  # without giving the Server operating system time to gracefully stop. This
  # may lead to data loss, it’s equivalent to pulling the power cord and
  # plugging it in again. Reset should only be used when reboot does not work.
  label def hardware_reset
    unless vm_host.allocation_state == "draining" || vm_host.vms_dataset.empty?
      fail "Host has VMs and is not in draining state"
    end

    vm_host.hardware_reset

    # Attempt to hop to reboot immediately after sending the hardware reset
    # signal.
    # The reboot may:
    # 1. Fail, if the host is unreachable, which is a typical reason for a
    #    hardware reset.
    # 2. Succeed, if the host is reachable; however, the hardware reset may
    #    interrupt the reboot.
    # Regardless, the hardware reset will proceed, and upon completion, the
    # host will receive a new boot id, allowing the sequence to continue
    # without an additional reboot.
    hop_reboot
  end

  label def prep_reinstall_os
    register_deadline("create_addresses", 10 * 60, message: "start reinstalling the operating system")
    vm_host.lock!
    unless vm_host.vms_dataset.empty? && vm_host.slices_dataset.empty?
      vm_host.update(allocation_state: "draining")
      nap 30
    end

    boot_images = vm_host.boot_images_dataset.distinct.select_order_map(:name).select { Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig(it, vm_host.arch) }
    vm_host.vhost_block_backends_dataset.destroy
    vm_host.boot_images_dataset.destroy
    vm_host.storage_devices_dataset.destroy
    vm_host.cpus_dataset.delete(force: true)
    vm_host.update(allocation_state: "unprepared", packet_loss_probe_peer_ids: nil)
    self.default_boot_images = boot_images
    self.vhost_block_backend_version = Config.vhost_block_backend_version
    hop_reinstall_os
  end

  label def reinstall_os
    root_key = Net::SSH::KeyFactory.load_data_private_key(Config.hetzner_ssh_private_key, Config.hetzner_ssh_private_key_passphrase, false)
    vm_host.provider.api.enable_rescue(hetzner_ssh_public_key: "#{root_key.ssh_type} #{[root_key.to_blob].pack("m0")}")
    hop_reset_for_reinstall
  end

  label def reset_for_reinstall
    vm_host.hardware_reset
    hop_start
  end

  label def verify_hugepages
    host_meminfo = sshable.cmd("cat /proc/meminfo")
    fail "Couldn't set hugepage size to 1G" unless host_meminfo.match?(/^Hugepagesize:\s+1048576 kB$/)

    total_hugepages_match = host_meminfo.match(/^HugePages_Total:\s+(\d+)$/)
    fail "Couldn't extract total hugepage count" unless total_hugepages_match

    free_hugepages_match = host_meminfo.match(/^HugePages_Free:\s+(\d+)$/)
    fail "Couldn't extract free hugepage count" unless free_hugepages_match

    available_memory_match = host_meminfo.match(/^MemAvailable:\s+(\d+) kB$/)
    fail "Couldn't extract available memory" unless available_memory_match
    fail "Insufficient memory left for the host OS" if Integer(available_memory_match.captures.first) < 2 * 1024 * 1024

    total_hugepages = Integer(total_hugepages_match.captures.first)
    free_hugepages = Integer(free_hugepages_match.captures.first)

    fail "Hugepages are already in use" unless total_hugepages == free_hugepages

    vm_host.lock! # serialize the recompute against concurrent destroys decrementing used_hugepages_1g

    total_vm_mem_gib = if vm_host.accepts_slices
      vm_host.slices_dataset.sum(:total_memory_gib) || 0
    else
      vm_host.active_vms_dataset.sum(:memory_gib) || 0
    end
    fail "Not enough hugepages for VMs" unless total_hugepages >= total_vm_mem_gib

    vm_host.update(
      total_hugepages_1g: total_hugepages,
      used_hugepages_1g: total_vm_mem_gib,
    )

    hop_start_slices
  end

  label def start_slices
    vm_host.slices.each { |slice|
      slice.incr_start_after_host_reboot
    }

    hop_start_vms
  end

  label def start_vms
    vm_host.vms.each { |vm|
      vm.incr_start_after_host_reboot
    }

    when_graceful_reboot_set? do
      fail "BUG: VmHost not in draining state" unless vm_host.allocation_state == "draining"

      unless vm_host.patch_set?
        vm_host.update(allocation_state: "accepting")
        decr_graceful_reboot
      end
    end

    if (allocation_state = allocation_state_before_clock_source_reboot)
      vm_host.update(allocation_state:)
    end

    if vm_host.allocation_state == "unprepared"
      vm_host.update(allocation_state: "accepting")
      incr_enable_packet_loss_probe
    end

    delete_from_stack("install_os", "default_boot_images", "vhost_block_backend_version", "clock_source_reboots", "allocation_state_before_clock_source_reboot")
    hop_configure_metrics
  end

  label def prep_graceful_reboot
    case vm_host.allocation_state
    when "accepting"
      vm_host.update(allocation_state: "draining")
    when "draining"
      # nothing
    else
      fail "BUG: VmHost not in accepting or draining state"
    end

    if vm_host.vms_dataset.empty?
      hop_prep_reboot
    end

    nap 30
  end

  label def configure_metrics
    metrics_dir = vm_host.metrics_config[:metrics_dir]
    sshable.cmd("mkdir -p :metrics_dir", metrics_dir:)
    sshable.write_file("#{metrics_dir}/config.json", vm_host.metrics_config.to_json, user: :current)

    metrics_service = <<SERVICE
[Unit]
Description=VmHost Metrics Collection
After=network-online.target

[Service]
Type=oneshot
User=rhizome
ExecStart=/home/rhizome/common/bin/metrics-collector #{metrics_dir}
StandardOutput=journal
StandardError=journal
SERVICE
    sshable.write_file("/etc/systemd/system/vmhost-metrics.service", metrics_service)

    metrics_interval = vm_host.metrics_config[:interval] || "15s"

    metrics_timer = <<TIMER
[Unit]
Description=Run VmHost Metrics Collection Periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=#{metrics_interval}
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER
    sshable.write_file("/etc/systemd/system/vmhost-metrics.timer", metrics_timer)

    sshable.cmd("sudo systemctl daemon-reload")
    sshable.cmd("sudo systemctl enable --now vmhost-metrics.timer")
    sshable.cmd("sudo host/bin/setup-nvme-write-metrics")

    hop_wait
  end

  label def patch
    sshable = vm_host.sshable

    case sshable.d_check("apply_patches")
    when "Succeeded"
      sshable.d_clean("apply_patches")
      delete_from_stack("custom_kernel_version") if custom_kernel_version == false
      hop_prep_reboot
    when "Failed", "NotStarted"
      if custom_kernel_version == false
        sshable.d_run("apply_patches", "sudo", "host/bin/remove-custom-kernel")
      elsif custom_kernel_version
        unless (sha256 = CUSTOM_KERNELS[[vm_host.os_version, vm_host.arch, custom_kernel_version]])
          fail "No custom kernel #{custom_kernel_version} for #{vm_host.os_version} #{vm_host.arch}"
        end

        key = self.class.custom_kernel_key(vm_host.os_version, vm_host.arch, custom_kernel_version)
        url = Prog::DownloadBootImage.r2_signed_url(key)
        sshable.d_run("apply_patches", "sudo", "host/bin/apply-patches", stdin: JSON.generate({url:, version: custom_kernel_version, sha256:}))
      else
        sshable.d_run("apply_patches", "sudo", "bash", "-c", "apt update && apt full-upgrade -y")
      end
    end

    nap 60
  end

  label def wait
    hardware_reset_and_reboot_checks

    when_checkup_set? do
      hop_unavailable if !available?
      check_boot_id
      decr_checkup
    end

    when_configure_metrics_set? do
      decr_configure_metrics
      hop_configure_metrics
    end

    when_configure_storage_trim_set? do
      decr_configure_storage_trim
      hop_configure_storage_trim
    end

    when_configure_log_limits_set? do
      decr_configure_log_limits
      push Prog::SetupLogLimits
    end

    when_enable_csum_guard_set? do
      hop_enable_csum_guard
    end

    # Checked after enable, so a host with both set ends up without the
    # guard.
    when_disable_csum_guard_set? do
      hop_disable_csum_guard
    end

    when_enable_ktls_guard_set? do
      decr_enable_ktls_guard
      push Prog::SetupKtlsGuard, {"enable" => true}
    end

    # Checked after enable, so a host with both set ends up without the
    # guard.
    when_disable_ktls_guard_set? do
      decr_disable_ktls_guard
      push Prog::SetupKtlsGuard, {"enable" => false}
    end

    when_enable_veth_gro_set? do
      hop_enable_veth_gro
    end

    when_disable_veth_gro_set? do
      hop_disable_veth_gro
    end

    when_enable_packet_loss_probe_set? do
      hop_enable_packet_loss_probe
    end

    when_disable_packet_loss_probe_set? do
      hop_disable_packet_loss_probe
    end

    when_upgrade_ubiblk_set? do
      hop_upgrade_ubiblk
    end

    when_patch_set? do
      unless vm_host.allocation_state == "draining"
        vm_host.update(allocation_state: "draining")
        self.accepting_before_patch = true
      end

      if vm_host.vms_dataset.empty?
        if accepting_before_patch
          # Move back to accepting post-reboot if it was accepting before patch semaphore set
          incr_graceful_reboot
          delete_from_stack("accepting_before_patch")
        end
        decr_patch
        register_deadline("prep_reboot", 10 * 60, message: "finish patching")
        hop_patch
      end

      nap 60
    end

    nap 6 * 60 * 60
  end

  label def configure_storage_trim
    hop_push :wait, Prog::SetupStorageTrim
  end

  # Decremented even when the setup paged, so a rollout moves past a
  # failing host.
  label def enable_csum_guard
    if retval
      decr_enable_csum_guard
      hop_wait
    end

    push Prog::SetupCsumGuard, {"enable" => true}
  end

  label def disable_csum_guard
    if retval
      decr_disable_csum_guard
      hop_wait
    end

    push Prog::SetupCsumGuard, {"enable" => false}
  end

  label def enable_veth_gro
    if retval
      decr_enable_veth_gro
      hop_wait
    end

    push Prog::SetupVethGro, {"enable" => true}
  end

  label def disable_veth_gro
    if retval
      decr_disable_veth_gro
      hop_wait
    end

    push Prog::SetupVethGro, {"enable" => false}
  end

  label def enable_packet_loss_probe
    if retval
      decr_enable_packet_loss_probe
      hop_wait
    end

    register_deadline("wait", 10 * 60, message: "finish setting up packet loss probe")
    push Prog::SetupPacketLossProbe, {"enable" => true}
  end

  label def disable_packet_loss_probe
    if retval
      decr_disable_packet_loss_probe
      hop_wait
    end

    register_deadline("wait", 10 * 60, message: "finish setting up packet loss probe")
    push Prog::SetupPacketLossProbe, {"enable" => false}
  end

  label def upgrade_ubiblk
    decr_upgrade_ubiblk
    version = Config.vhost_block_backend_version
    if vm_host.vhost_block_backends.any? { it.version == version }
      Clog.emit("Skipping ubiblk upgrade, version already installed", ubiblk_upgrade_skipped: {vm_host_ubid: vm_host.ubid, version:})
      hop_wait
    end

    register_deadline("wait", 15 * 60, message: "finish upgrading ubiblk")
    Prog::Storage::SetupVhostBlockBackend.assemble(vm_host.id, version, parent_id: strand.id)
    hop_wait_upgrade_ubiblk
  end

  label def wait_upgrade_ubiblk
    reap(:wait)
  end

  label def unavailable
    hardware_reset_and_reboot_checks

    if available?
      decr_checkup
      check_boot_id
      # NICs that left a rekey pass while the host was down
      nic_ids = Nic.where(vm_id: vm_host.vms_dataset.select(:id)).select(:id)
      Nic.incr_repopulate(Semaphore.where(strand_id: nic_ids, name: "rekey_skipped").select(:strand_id))
      hop_wait
    end

    hop_recover_clock_source if clock_source_recovery_needed?

    register_deadline("wait", 90, message: "become available")
    nap 30
  end

  label def destroy
    decr_destroy

    unless vm_host.allocation_state == "draining"
      vm_host.update(allocation_state: "draining")
      nap 5
    end

    unless vm_host.vms.empty?
      Clog.emit("Cannot destroy the vm host with active virtual machines, first clean them up", vm_host)
      nap 15
    end

    # Resolve host-keyed pages so they don't orphan after the host is gone.
    %w[VmHostDnsEgressIpv4 VmHostDnsEgressIpv6 VmHostKernelTainted GithubRunnerMetricsInvalid PacketLossProbeFailed].each do |tag|
      Page.from_tag_parts(tag, vm_host.id)&.incr_resolve
    end
    vm_host.destroy
    sshable.destroy

    pop "vm host deleted"
  end

  def get_boot_id
    sshable.cmd("cat /proc/sys/kernel/random/boot_id").strip
  end

  def hardware_reset_and_reboot_checks
    when_reinstall_os_set? do
      fail "BUG: reinstall_os is set but install_os is not" unless install_os
      decr_reinstall_os
      delete_from_stack("deadline_notified")
      hop_prep_reinstall_os
    end

    when_graceful_reboot_set? do
      hop_prep_graceful_reboot
    end

    when_reboot_set? do
      hop_prep_reboot
    end

    when_hardware_reset_set? do
      hop_prep_hardware_reset
    end
  end

  # Detect an out-of-band reboot: if the host's live boot_id differs from the one we
  # recorded, it rebooted without us, so page, adopt the new id, and restart its VMs.
  # The host was already up, so we skip the fresh-reboot verify checks and start directly.
  def check_boot_id
    boot_id = get_boot_id
    return if boot_id == vm_host.last_boot_id || vm_host.last_boot_id.nil?

    Prog::PageNexus.assemble("Recorded last_boot_id of #{vm_host.ubid} differs from the actual boot_id; treating as an out-of-band reboot and restarting its VMs", ["LastBootIDDiscrepancy", vm_host.ubid], vm_host.ubid, resource_id: vm_host.id, severity: "info")
    vm_host.update(last_boot_id: boot_id)
    hop_start_slices
  end

  def available?
    session = sshable.connect
    vm_host.perform_health_checks(session, test_file_suffix: "respirate")
  rescue
    false
  end

  def destroy_runners_and_pool_vms
    pool_vm_ids = vm_host.vms_dataset.exclude(pool_id: nil).for_no_key_update.select_map(:id)

    runners = GithubRunner.where(vm_id: vm_host.vms_dataset.select(:id)).eager(:semaphores, installation: :project).all
    runners.each do |runner|
      runner.provision_spare_runner
      runner.incr_destroy
    end

    pool_vms = Vm.where(id: pool_vm_ids).exclude(id: runners.map(&:vm_id))
    pool_subnets = PrivateSubnet.where(id: Nic.where(vm_id: pool_vms.select(:id)).select(:private_subnet_id))
    pool_subnets.all { it.firewalls_dataset.destroy }
    PrivateSubnet.incr_destroy(pool_subnets.select(:id))
    pool_vms.update(display_state: "deleting")
    Vm.incr_destroy(pool_vms.select(:id))
  end

  def clock_source_recovery_needed?
    return false unless vm_host.location_id == Location::GITHUB_RUNNERS_ID && vm_host.last_boot_id
    return false if clock_source_reboots.to_i >= MAX_CLOCK_SOURCE_REBOOTS
    return false unless vm_host.vms_dataset.where(pool_id: nil).exclude(id: GithubRunner.exclude(vm_id: nil).select(:vm_id)).empty?

    get_boot_id != vm_host.last_boot_id && !vm_host.check_clock_source(sshable.connect)
  rescue
    false
  end

  def self.custom_kernel_key(os_version, arch, version)
    "kernel-#{os_version}-#{arch}-#{version.tr("+", "-")}.tar.gz"
  end

  # The version is in the bottom frame, because a child prog can be on top.
  def self.set_custom_kernel_version(vm_host_ids, version)
    Strand.where(id: vm_host_ids, prog: "Vm::HostNexus")
      .update(stack: Sequel.pg_jsonb_op(:stack).set(["-1", "custom_kernel_version"], Sequel.pg_jsonb_wrap(version)))
  end

  def self.custom_kernel_version(vm_host_id)
    Strand.with_pk!(vm_host_id).stack.last["custom_kernel_version"]
  end

  def self.custom_kernel_strands(version)
    Strand.where(prog: "Vm::HostNexus")
      .where(Sequel.pg_jsonb_op(:stack).get(-1).get_text("custom_kernel_version") => version.to_s)
  end
end

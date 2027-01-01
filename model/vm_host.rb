# frozen_string_literal: true

require_relative "../model"
require_relative "../lib/system_parser"

class VmHost < Sequel::Model
  one_to_one :strand, key: :id
  one_to_one :sshable, key: :id, read_only: true
  one_to_many :vms, read_only: true
  one_to_many :assigned_subnets, key: :routed_to_host_id, class: :Address, read_only: true
  one_to_one :provider, key: :id, class: :HostProvider, read_only: true
  one_to_one :inventory, key: :id, class: :VmHostInventory, read_only: true
  one_to_many :assigned_host_addresses, key: :host_id, read_only: true
  one_to_many :vhost_block_backends, adder: nil, remover: nil, clearer: nil
  one_to_many :storage_devices, remover: nil, clearer: nil
  one_to_many :pci_devices, read_only: true
  one_to_many :boot_images, read_only: true
  one_to_many :slices, class: :VmHostSlice, read_only: true
  one_to_many :cpus, class: :VmHostCpu, read_only: true
  many_to_one :location, read_only: true
  one_to_many :gpu_partitions, read_only: true

  many_to_many :assigned_vm_addresses, join_table: :address, left_key: :routed_to_host_id, right_key: :id, right_primary_key: :address_id, read_only: true

  plugin :association_dependencies, assigned_host_addresses: :destroy, assigned_subnets: :destroy, provider: :destroy, storage_devices: :destroy, pci_devices: :destroy, boot_images: :destroy, slices: :destroy, cpus: :destroy, vhost_block_backends: :destroy, gpu_partitions: :destroy

  plugin ResourceMethods
  plugin SemaphoreMethods, :checkup, :reboot, :hardware_reset, :destroy, :graceful_reboot, :configure_metrics, :patch,
    :enable_csum_guard, :disable_csum_guard, :enable_ktls_guard, :disable_ktls_guard, :enable_veth_gro, :disable_veth_gro,
    :upgrade_ubiblk, :configure_storage_trim, :configure_log_limits,
    :enable_packet_loss_probe, :disable_packet_loss_probe, :repair_systemd_unit_dir, :reinstall_os
  include HealthMonitorMethods
  include MetricsTargetMethods

  # Vm::HostNexus labels in which the host may be down
  DOWN_STRAND_LABELS = %w[unavailable prep_reboot reboot prep_hardware_reset hardware_reset].freeze

  PACKET_LOSS_PROBE_PEER_COUNT = 5
  PACKET_LOSS_PROBE_SAME_DATA_CENTER_PEER_COUNT = 3

  def ember
    @ember ||= VmHostEmber.new(self) if accepts_embers
  end

  def active_vms_dataset
    vms_dataset.exclude(display_state: "deleting")
  end

  def host_prefix
    net6.netmask.prefix_len
  end

  def provider_name
    provider&.provider_name
  end

  def leaseweb? = HostProvider::LEASEWEB_PROVIDER_NAMES.include?(provider_name)

  def provider_api? = HostProvider::API_PROVIDER_NAMES.include?(provider_name)

  def sshable_host
    sshable.host
  end

  def admin_ssh_user
    "root"
  end

  # Compute the IPv6 Subnet that can be used to address the host
  # itself, and should not be delegated to any VMs.
  #
  # The default prefix length is 79, so that customers can be given a
  # /80 for their own exclusive use, and paired is the adjacent /80
  # for Clover's use on behalf of that VM.  This leaves 15 bits of
  # entropy relative to the customary /64 allocated to a real device.
  #
  # Offering a /80 to the VM renders nicely in the IPv6 format, as
  # it's 5 * 16, and each delimited part of IPv6 is 16 bits.
  #
  # A /80 is the longest prefix that is divisible by 16 and contains
  # multiple /96 subnets within it.  /96 is of special significance
  # because it contains enough space within it to hold the IPv4
  # address space, i.e. leaving the door open for schemes relying on
  # SIIT translation: https://datatracker.ietf.org/doc/html/rfc7915
  def ip6_reserved_network(prefix = 79)
    # Interpret a nil ip6 address and a not-nil network as there being
    # no network reserved for the host in net6.
    #
    # The reason: some vendors prefer to delegate a network that
    # bypasses neighbor discovery protocol (NDP) that is different
    # than the network customarily assigned to the physical network
    # interface.
    #
    # And on at least one, the network interface *must* respond to
    # neighbor discovery for that customary network/IP in order to be
    # routed the delegated /64.  The two networks have no overlap with
    # one another.  So alas, our ability to auto-configure from the
    # host in such a case is limited.
    return nil if ip6.nil? && !net6.nil?
    fail "BUG: host prefix must be is shorter than reserved prefix" unless host_prefix < prefix

    NetAddr::IPv6Net.new(ip6, NetAddr::Mask128.new(prefix))
  end

  # Generate a random network that is a slice of the host's network
  # for delegation to a VM.
  def ip6_random_vm_network
    return nil unless net6

    prefix = host_prefix + 15
    # We generate 2 bytes of entropy for the lower bits
    # and append them to the host's network. This way,
    # the first X bits are the same as the host's network.
    # And the next 16 bits are random. To achieve that, we shift
    # the random number to the left by (128 - prefix - 1) bits.
    # This way, the random number is placed in the correct position.
    # With a simple example:
    # Let's say we have a /64 network: 0:0:0:0::/64
    # This can be expanded to: 0:0:0:0:0:0:0:0/64
    # With even further expansion: 0000:0000:0000:0000:0000:0000:0000:0000/64
    # Now, we can generate a random number between 2 and 2**16 (65536). This
    # will be our next 2 bytes. Let's say the random number is 5001. In base 16,
    # this is 0x1389.
    # Now, if we shift it by 48 bits (3 octets) as it is in ipv6 addresses:
    # 1389:0:0:0
    # now if we OR it with the host's network:
    # 0:0:0:0:0:0:0:0 | 0:0:0:0:1389:0:0:0  = 0:0:0:0:1389:0:0:0/80
    # We are not done yet, if you realized, we are masking it with 79 not 80.
    # Because this /79 is later split into 2 /80s for internal and external use.
    # Therefore, the network we return is:
    # 2a01:4f9:2b:35a:1388:0:0:0/79
    # and the two /80 networks are:
    # 2a01:4f9:2b:35a:1388:0:0:0/80 and 2a01:4f9:2b:35a:1389:0:0:0/80
    lower_bits = SecureRandom.random_number(2...2**16) << (128 - prefix - 1)

    # Combine it with the higher bits for the host.
    proposal = NetAddr::IPv6Net.new(
      NetAddr::IPv6.new(net6.network.addr | lower_bits), NetAddr::Mask128.new(prefix),
    )

    # simplecov:disable
    fail "BUG: host should be supernet of randomized subnet" unless net6.rel(proposal) == 1
    # simplecov:enable

    case (rn = ip6_reserved_network(prefix)) && proposal.network.cmp(rn.network)
    when 0
      # Guard against choosing the host-reserved network for a guest
      # and try again.  Recursion is used here because it's a likely
      # code path, and if there's a bug, it's better to stack overflow
      # rather than loop forever.
      ip6_random_vm_network
    else
      proposal
    end
  end

  def ip4_random_vm_network
    res = DB[:ipv4_address]
      .join(:address, [:cidr])
      .where(cidr: assigned_subnets_dataset.select(:cidr))
      .exclude(assigned_vm_addresses_dataset.where(ip: Sequel[:ipv4_address][:ip]).select(1).exists)
      .order { random.function }
      # Concurrent allocations on the host see the same free addresses until
      # one of them commits. Lock the chosen address and skip the ones other
      # allocations have locked, so allocations in progress pick different
      # addresses instead of colliding on assigned_vm_address's unique key.
      # Lock only the ipv4_address row: every pick on a subnet joins the same
      # address row, and if that row were locked too, SKIP LOCKED would find
      # no address while another pick is in progress.
      .lock_style("FOR NO KEY UPDATE OF ipv4_address SKIP LOCKED")
      .first

    res ? [res.delete(:ip), Address.call(res)] : [nil, nil]
  end

  # IPv4 range to use for setting local_vetho_ip for VM in hosts.
  APIPA_RANGE = NetAddr::IPv4Net.parse("169.254.0.0/16").freeze

  # Calculate number of usable addresses in above range.  However, substract 1024.
  # If the random assignment conflict with an already used address, we increment
  # instead of looking for a different random assignment. Doing so can have problems
  # when you are near the top of the range, so carve out 1024 spots at the top of
  # the range. This should work correctly as long as a host does not run more than
  # 1024 VMs.
  #
  # we get 1 address here and use the next address to assign
  # route for vetho* and vethi* devices. So, we are splitting the local address
  # space to two but only store 1 of them for the existence check.
  # that's why the range is 2 * ((addr.len - 2) / 2)
  APIPA_LEN = ((APIPA_RANGE.len - 2) / 2) - 1024

  APIPA_MASK = NetAddr::Mask32.new(32).freeze

  def veth_pair_random_ip4_addr
    ips_string = vms_dataset.select_map(:local_vetho_ip).map { it.network.to_s }
    ip = APIPA_RANGE.nth(2 * SecureRandom.random_number(APIPA_LEN))
    ip = ip.next.next while ips_string.include?(ip.to_s)
    NetAddr::IPv4Net.new(ip, APIPA_MASK)
  end

  def sshable_address
    assigned_host_addresses_dataset.first { {family(ip) => 4} }
  end

  def self.available_to_project(project_id)
    dedicated_location_ids = Location.where(dedicated: true).select(:id)
    Sequel.|(
      Sequel.&({Sequel[:vm_host][:project_id] => nil}, Sequel.~(Sequel[:vm_host][:location_id] => dedicated_location_ids)),
      {Sequel[:vm_host][:project_id] => project_id},
    )
  end

  def self.packet_loss_probe_assignments
    provider = Sequel.case({HostProvider::LEASEWEB_EU_PROVIDER_NAME => HostProvider::LEASEWEB_PROVIDER_NAME}, :provider_name, :provider_name).as(:provider)
    partitions = exclude(allocation_state: "unprepared").left_join(:host_provider, id: :id).order(Sequel[:vm_host][:id])
      .select_hash_groups([:location_id, provider], [:data_center, Sequel[:vm_host][:id]])
    partitions.each_value.with_object({}) do |hosts, assignments|
      hashed = hosts.sort_by { |_, id| Digest::SHA256.digest(id) }
      positions = hashed.each_with_index.to_h { |(_, id), position| [id, position] }
      hosts.group_by(&:first).each do |data_center, mates|
        outside_count = [hosts.size - mates.size, PACKET_LOSS_PROBE_PEER_COUNT - [PACKET_LOSS_PROBE_SAME_DATA_CENTER_PEER_COUNT, mates.size - 1].min].min
        same_count = [mates.size - 1, PACKET_LOSS_PROBE_PEER_COUNT - outside_count].min
        mates.each_with_index do |(_, id), index|
          peers = Array.new(same_count) { |offset| mates[(index + offset + 1) % mates.size][1] }
          position = positions[id]
          while peers.size < same_count + outside_count
            position = (position + 1) % hashed.size
            peer_data_center, peer_id = hashed[position]
            peers << peer_id unless peer_data_center == data_center
          end
          assignments[id] = peers
        end
      end
    end
  end

  def io_cpu_count
    if total_cpus <= 64
      2
    else
      4
    end
  end

  def create_addresses(ip_records: nil)
    ip_records ||= provider.api.pull_ips
    return if ip_records.nil? || ip_records.empty?

    DB.transaction do
      ip_records.each do |ip_record|
        # Connectivity space reaches the netplan but never the address registry.
        next if ip_record.host_connectivity?

        ip_addr = ip_record.ip_address

        next if assigned_subnets.any? { |a| a.cidr.to_s == ip_addr }

        if Sshable.where(host: ip_record.source_host_ip).empty?
          fail "BUG: source host #{ip_record.source_host_ip} isn't added to the database"
        end

        adr = Address.create(cidr: ip_addr, routed_to_host_id: id)
        # A claimed address joins the host's set; a routed one opens its VM pool.
        if ip_record.host_only?
          AssignedHostAddress.create(host_id: id, ip: ip_addr, address_id: adr.id)
        else
          adr.populate_ipv4_addresses
        end
      end
    end

    Strand.create(prog: "SetupNftables", label: "start", stack: [{subject_id: id}]) unless allocation_state == "unprepared"
  end

  # Operational Functions

  # Introduced for refreshing rhizome programs via REPL.
  def install_rhizome
    Strand.create(prog: "InstallRhizome", label: "start", stack: [{subject_id: id, target_folder: "host"}])
  end

  # Introduced for downloading a new boot image via REPL.
  def download_boot_image(image_name, version: nil, custom_url: nil, download_r2: true)
    Strand.create(prog: "DownloadBootImage", label: "start", stack: [{subject_id: id, image_name:, custom_url:, version:, download_r2:}])
  end

  # Introduced for downloading firmware via REPL.
  def download_firmware(version_x64: nil, version_arm64: nil, sha256_x64: nil, sha256_arm64: nil)
    version, sha256 = (arch == "x64") ? [version_x64, sha256_x64] : [version_arm64, sha256_arm64]
    fail ArgumentError, "No version provided" if version.nil?
    fail ArgumentError, "No SHA-256 digest provided" if sha256.nil?

    Strand.create(prog: "DownloadFirmware", label: "start", stack: [{subject_id: id, version:, sha256:}])
  end

  # Introduced for downloading cloud hypervisor via REPL.
  def download_cloud_hypervisor(version_x64: nil, version_arm64: nil, sha256_ch_bin_x64: nil, sha256_ch_bin_arm64: nil, sha256_ch_remote_x64: nil, sha256_ch_remote_arm64: nil)
    version, sha256_ch_bin, sha256_ch_remote = if arch == "x64"
      [version_x64, sha256_ch_bin_x64, sha256_ch_remote_x64]
    elsif arch == "arm64"
      [version_arm64, sha256_ch_bin_arm64, sha256_ch_remote_arm64]
    else
      fail "BUG: unexpected architecture"
    end
    fail ArgumentError, "No version provided" if version.nil?

    Strand.create(prog: "DownloadCloudHypervisor", label: "start", stack: [{subject_id: id, version:, sha256_ch_bin:, sha256_ch_remote:}])
  end

  def set_data_center
    update(data_center: provider.api.pull_data_center)
  end

  def create_inventory
    VmHostInventory.create(provider.api.pull_inventory) { it.id = id }
  end

  def allow_slices
    update(accepts_slices: true)
  end

  def disallow_slices
    update(accepts_slices: false)
  end

  def set_server_name
    provider.api.set_server_name(ubid)
  end

  def reimage
    unless Config.development?
      fail "BUG: reimage is only allowed in development"
    end

    provider.api.reimage
  end

  # Cuts power to a Server and starts it again. This forcefully stops it
  # without giving the Server operating system time to gracefully stop. This
  # may lead to data loss, it’s equivalent to pulling the power cord and
  # plugging it in again. Reset should only be used when reboot does not work.
  def hardware_reset
    provider.api.hardware_reset
  end

  def power_on
    provider.api.power_on
  end

  def power_status
    provider.api.power_status
  end

  def storage_smart_failure_reason(ssh_session, devices)
    failures = devices.filter_map { |device_name|
      # readlink -f prints the path itself for a missing link
      if device_name.start_with?("disk/by-id/")
        device_id = device_name.delete_prefix("disk/by-id/")
        Clog.emit("Storage device is missing", {storage_device_missing: {vm_host_ubid: ubid, device_id:}})
        "storage device #{device_id} is missing"
      elsif device_name.start_with?("nvme")
        nvme_smart_failure_reason(ssh_session, device_name)
      else
        non_nvme_smart_failure_reason(ssh_session, device_name)
      end
    }
    failures.join(", ") unless failures.empty?
  end

  def non_nvme_smart_failure_reason(ssh_session, device_name)
    command = ["sudo smartctl -j -H /dev/:device_name"]
    command << "-d scsi" if device_name.start_with?("sd")
    command << "| jq .smart_status.passed"
    command = NetSsh.combine(*command)
    return if ssh_session.exec!(command, device_name:).strip == "true"

    Clog.emit("Device #{device_name} failed smartctl check on VmHost #{ubid}", {})
    "#{device_name} failed smartctl check"
  end

  def nvme_smart_failure_reason(ssh_session, device_name)
    smart = JSON.parse(ssh_session.exec!("sudo nvme smart-log -o json /dev/:device_name", device_name:))
    cw = Integer(smart["critical_warning"])
    avail_spare = Integer(smart["avail_spare"])
    spare_thresh = Integer(smart["spare_thresh"])

    # For github runner hosts, allow critical warning 0x4 (reliability
    # degraded, end of warranty) and no warning 0x0. For other hosts, we will
    # page on 0x4 so that we can proactively move workloads off the host
    # before they experience failures.
    allowed_cw = if location_id == Location::GITHUB_RUNNERS_ID
      [0, 4]
    else
      [0]
    end

    return if allowed_cw.include?(cw) && avail_spare > spare_thresh

    Clog.emit("Device #{device_name} failed nvme smart-log check on VmHost #{ubid}", {critical_warning: cw, avail_spare:, spare_thresh:})
    "#{device_name} failed nvme smart-log check (critical_warning: #{cw}, avail_spare: #{avail_spare}, spare_thresh: #{spare_thresh})"
  end

  def storage_read_write_failure_reason(ssh_session, devices, test_file_suffix:)
    lsblk_json_info = ssh_session.exec!("lsblk --json")
    devices_with_mount_points = devices.map { |device| SystemParser.get_device_mount_points_from_lsblk_json(lsblk_json_info, device) }

    all_mount_points = []
    devices_with_mount_points.each do |device_mount_points|
      device_mount_points.each_value do |mount_points|
        all_mount_points.concat(mount_points)
      end
    end

    all_mount_points.uniq.each do |mount_point|
      file_name = File.join(mount_point, "test-file-#{test_file_suffix}")

      command = NetSsh.command("head -c 1M </dev/zero > :file_name", file_name:)
      write_result = ssh_session.exec!("sudo bash -c :command", command:)
      write_status = write_result.exitstatus == 0
      hash_result = ssh_session.exec!("sha256sum :file_name", file_name:)
      hash_status = hash_result.strip == "30e14955ebf1352266dc2ff8067e68104607e750abb9d3b36582b8af909fcb58  #{file_name}"
      delete_result = ssh_session.exec!("sudo rm :file_name", file_name:)
      delete_status = delete_result.exitstatus == 0

      unless write_status && hash_status && delete_status
        failure_reasons = []
        failure_reasons << "Write failed (exitstatus=#{write_result.exitstatus}, output=#{write_result.strip})" unless write_status
        failure_reasons << "Hash check failed (expected hash mismatch, output=#{hash_result.strip})" unless hash_status
        failure_reasons << "Delete failed (exitstatus=#{delete_result.exitstatus}, output=#{delete_result.strip})" unless delete_status

        Clog.emit("Failed to perform write/read/delete on mountpoint #{mount_point} on VmHost #{ubid}: #{failure_reasons.join("; ")}", {})
        return "write/read/delete failed on mountpoint #{mount_point}"
      end
    end

    nil
  end

  def storage_kernel_logs_failure_reason(ssh_session, devices)
    kernel_logs = ssh_session.exec!("sudo journalctl -kS -1min --no-pager")
    return "kernel logs are not readable" unless kernel_logs.exitstatus == 0

    error_count = kernel_logs.scan(/Buffer I\/O error on dev (\w+)/).tally
    return if error_count.empty?

    Clog.emit("found error on kernel logs. devices with error_count: #{error_count} on VmHost #{ubid}", {})
    "buffer I/O errors on #{error_count.keys.join(", ")} in kernel logs"
  end

  def clock_source_failure_reason(ssh_session)
    clock_source = ssh_session.exec!("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").strip
    clock_status = if arch == "arm64"
      clock_source == "arch_sys_counter"
    else
      clock_source.start_with?("tsc")
    end

    return if clock_status

    Clog.emit("unexpected clock source", {unexpected_clock_source: {vm_host_ubid: ubid, clock_source:}})
    "unexpected clock source: #{clock_source}"
  end

  # The reboot deadline pages if the host does not come back.
  def page_on_sshable_failure?
    super && strand.label != "reboot"
  end

  def init_health_monitor_session
    {
      ssh_session: sshable.start_fresh_session,
    }
  end

  def init_metrics_export_session
    {
      ssh_session: sshable.start_fresh_session,
    }
  end

  def export_metrics(session:, tsdb_client:)
    count = super

    begin
      export_github_runner_metrics(session)
    rescue Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS
      raise
    rescue => ex
      # Raising would drop the session, and so delay the host's own metrics.
      @github_runner_metrics_client = nil
      Clog.emit("GitHub runner metrics export has failed.", {github_runner_metrics_export_failure: Util.exception_to_hash(ex, into: {ubid:})})
    end

    count
  end

  def export_github_runner_metrics(session)
    return unless Config.github_runner_metrics_project_id && (tsdb_client = @github_runner_metrics_client ||= GithubRunner.victoria_metrics_client)

    # feature_flags isn't indexed, so this checks the flag of the loaded projects.
    runners = GithubRunner.where(vm_id: vms_dataset.select(:id)).eager(:project).all.select { it.project.get_ff_github_runner_metrics }
    return if runners.empty?

    ready_vm_names = []
    labels_by_vm_name = runners.to_h do |runner|
      vm_ubid = UBID.to_ubid(runner.vm_id)
      vm_name = Vm.ubid_to_name(vm_ubid)
      ready_vm_names << vm_name if runner.ready_at
      [vm_name, {"ubicloud_resource_id" => runner.ubid, "vm" => vm_ubid, "vm_host" => ubid}]
    end
    # A VM with invalid output isn't read again, and keeps the page open until
    # it is gone.
    invalid = @github_runner_metrics_invalid ||= Set.new
    invalid.keep_if { labels_by_vm_name.key?(it) }
    vm_names = labels_by_vm_name.keys - invalid.to_a
    return if vm_names.empty?

    cmd_args = {session: session[:ssh_session], timeout: 30, log: false}
    output = sshable.cmd("host/bin/runner-metrics-collect read :shelljoin_vm_names", shelljoin_vm_names: vm_names, **cmd_args)
    result = GithubRunnerMetrics.parse(output, labels_by_vm_name)
    log_missing_github_runner_metrics_agents(result.missing & ready_vm_names, labels_by_vm_name)
    errors = result.errors
    unless result.acks.empty?
      tsdb_client.import_prometheus(VictoriaMetrics::Client::Scrape.new(time: Time.now, samples: result.samples))
      ack_output = sshable.cmd("host/bin/runner-metrics-collect ack", stdin: result.acks.join("\n"), **cmd_args)
      errors = errors.merge(GithubRunnerMetrics.parse(ack_output, labels_by_vm_name).errors)
    end

    # The agents write only validated entries, so anything else means a
    # compromised agent or a broken host.
    if !errors.empty?
      invalid.merge(errors.keys)
      Clog.emit("Invalid GitHub runner metrics", {invalid_github_runner_metrics: {ubid:, errors:}})
      Prog::PageNexus.assemble("Invalid GitHub runner metrics on #{ubid}", github_runner_metrics_page_tag, ubid, resource_id: id)
      @github_runner_metrics_valid = false
    elsif invalid.empty? && !result.acks.empty?
      resolve_github_runner_metrics_page
    end
  end

  # An agent stops for good if its guest writes invalid data, but also with the
  # VM, shortly before the runner is gone. So log, once, that it isn't running
  # after it wasn't in 12 exports, about a minute. This state, the invalid VMs,
  # the page's and the client are kept on the host, as a failing host export
  # renews sessions.
  def log_missing_github_runner_metrics_agents(vm_names, labels_by_vm_name)
    counts = @github_runner_metrics_missing ||= {}
    counts.keep_if { |vm_name, _| vm_names.include?(vm_name) }
    vm_names.each do |vm_name|
      counts[vm_name] = counts.fetch(vm_name, 0) + 1
      next unless counts[vm_name] == 12

      Clog.emit("GitHub runner metrics agent is not running", {github_runner_metrics_missing: labels_by_vm_name[vm_name]})
    end
  end

  def github_runner_metrics_page_tag
    ["GithubRunnerMetricsInvalid", id]
  end

  # Looks for the page once, and again after paging.
  def resolve_github_runner_metrics_page
    return if @github_runner_metrics_valid

    Page.from_tag_parts(*github_runner_metrics_page_tag)&.incr_resolve
    @github_runner_metrics_valid = true
  end

  def disk_device_ids
    storage_devices.flat_map { |sd| sd.unix_device_list }
  end

  def disk_device_names(ssh_session)
    disk_device_ids.map { |id| ssh_session.exec!("readlink -f /dev/disk/by-id/:id", id:).delete_prefix("/dev/").strip }
  end

  def perform_health_checks(ssh_session, test_file_suffix: "monitor")
    !health_check_failure_reason(ssh_session, test_file_suffix:)
  end

  def health_check_failure_reason(ssh_session, test_file_suffix: "monitor")
    device_names = disk_device_names(ssh_session)
    storage_smart_failure_reason(ssh_session, device_names) ||
      storage_read_write_failure_reason(ssh_session, device_names, test_file_suffix:) ||
      storage_kernel_logs_failure_reason(ssh_session, device_names) ||
      clock_source_failure_reason(ssh_session) ||
      systemd_failure_reason(ssh_session)
  end

  def systemd_failure_reason(ssh_session)
    return if ssh_session.exec!("timeout 10 sudo systemctl show --property=SystemState --value").exitstatus == 0

    Clog.emit("systemd does not respond", {systemd_not_responding: {vm_host_ubid: ubid}})
    "systemd does not respond"
  end

  # The same upstream resolvers the per-VM dnsmasq forwards to (see
  # cloudinit in rhizome/host/lib/vm_setup.rb): the host's root
  # namespace shares the uplink path with the VM DNS egress leg of
  # each family.
  DNS_EGRESS_UPSTREAMS = {"4" => "8.8.8.8", "6" => "2606:4700:4700::1111"}.freeze

  # A root SOA query has an answer at every resolver, so a negative DNS
  # answer cannot read as an egress failure: only a response that never
  # arrives (Resolv::ResolvError, or the timeout kill) exits nonzero.
  DNS_EGRESS_PROBE = "timeout 5 ruby -rresolv -e 'd = Resolv::DNS.new(nameserver: [ARGV[0]]); d.timeouts = 2; d.getresource(\".\", Resolv::DNS::Resource::IN::SOA)' -- :nameserver"

  def check_pulse(session:, previous_pulse:)
    reading = begin
      perform_health_checks(session[:ssh_session]) ? "up" : "down"
    rescue IOError, Errno::ECONNRESET
      raise
    rescue => e
      Clog.emit("Exception in VmHost #{ubid}", Util.exception_to_hash(e))
      "down"
    end
    pulse = aggregate_readings(previous_pulse:, reading:)

    if pulse[:reading] == "down" && pulse[:reading_rpt] > 5 && Time.now - pulse[:reading_chg] > 30 && !checkup_set?(cached: false)
      incr_checkup
    end

    pulse.merge!(dns_egress_pulse(session, previous_pulse, "4"))
    pulse.merge!(dns_egress_pulse(session, previous_pulse, "6")) if net6 && !ipv6_disabled
    pulse.merge!(kernel_taint_pulse(session, previous_pulse))

    pulse
  end

  KERNEL_TAINT_PAGE_FLAGS = {"machine check" => 1 << 4, "bad page" => 1 << 5, "oops" => 1 << 7, "soft lockup" => 1 << 14}.freeze
  KERNEL_TAINT_HARDWARE_FLAGS = ["machine check", "bad page"].freeze

  # The flags stay set until reboot, so act only when they change: paging
  # on every pulse would cancel an operator's resolve of the page.
  def kernel_taint_pulse(session, previous_pulse)
    taint = begin
      Integer(session[:ssh_session].exec!("cat /proc/sys/kernel/tainted").strip, 10)
    rescue IOError, Errno::ECONNRESET
      raise
    rescue => e
      Clog.emit("Kernel taint read exception on VmHost #{ubid}", Util.exception_to_hash(e))
      return previous_pulse.slice(:kernel_taint_flags)
    end

    flags = KERNEL_TAINT_PAGE_FLAGS.filter_map { |name, bit| name if taint.anybits?(bit) }
    unless flags == previous_pulse[:kernel_taint_flags]
      if flags.empty?
        Page.from_tag_parts("VmHostKernelTainted", id)&.incr_resolve
      else
        severity = flags.intersect?(KERNEL_TAINT_HARDWARE_FLAGS) ? "warning" : "info"
        Prog::PageNexus.assemble("#{ubid} kernel tainted (#{flags.join(", ")}): investigate", ["VmHostKernelTainted", id], ubid, resource_id: id, severity:, extra_data: {"taint" => taint})
      end
    end

    {kernel_taint_flags: flags}
  end

  # DNS egress failures page (severity warning) instead of feeding the
  # up/down pulse: an upstream DNS family outage must not make a healthy
  # host look down, but it silently halves the failover margin of the
  # dual-stack VM resolvers, so it must not stay unnoticed either.
  def dns_egress_pulse(session, previous_pulse, family)
    reading = begin
      (session[:ssh_session].exec!(DNS_EGRESS_PROBE, nameserver: DNS_EGRESS_UPSTREAMS.fetch(family)).exitstatus == 0) ? "up" : "down"
    rescue IOError, Errno::ECONNRESET
      raise
    rescue => e
      Clog.emit("DNS egress probe exception on VmHost #{ubid}", Util.exception_to_hash(e))
      "down"
    end

    repeat = previous_pulse[:"dns_egress#{family}"] == reading
    rpt = repeat ? previous_pulse[:"dns_egress#{family}_rpt"] + 1 : 1
    chg = repeat ? previous_pulse[:"dns_egress#{family}_chg"] : Time.now

    if reading == "up"
      Page.from_tag_parts("VmHostDnsEgressIpv#{family}", id)&.incr_resolve
    elsif rpt >= 5 && Time.now - chg >= 300
      Prog::PageNexus.assemble("#{ubid} IPv#{family} DNS egress failing", ["VmHostDnsEgressIpv#{family}", id], ubid, resource_id: id, severity: "warning")
    end

    {"dns_egress#{family}": reading, "dns_egress#{family}_rpt": rpt, "dns_egress#{family}_chg": chg}
  end

  def available_storage_gib
    storage_devices.sum(&:available_storage_gib)
  end

  def total_storage_gib
    storage_devices.sum(&:total_storage_gib)
  end

  def metrics_config
    {
      endpoints: [
        "http://localhost:9100/metrics",
      ],
      max_file_retention: 120,
      interval: "30s",
      additional_labels: {ubicloud_resource_id: ubid, location_name: location.name, location_display_name: location.display_name, data_center:}.compact,
      exclude_metrics: [
        "[{,]device=\"vetho",
        "^(# (HELP|TYPE) )?(node_cpu_frequency_|node_cpu_scaling_(frequency_(min|max)_hertz|governor)|node_schedstat_|node_cooling_device_|node_scrape_collector_)",
      ],
      metrics_dir: "/home/rhizome/host/metrics",
      project_id: Config.monitoring_service_project_id,
    }
  end

  def move_to_location(target_location_id)
    if location_id == target_location_id
      Clog.emit("VmHost is already in this location")
      return
    end
    target_location = Location.with_pk!(target_location_id)

    target_image_names = %w[github-ubuntu-2404 github-ubuntu-2204].freeze
    target_image_names += %w[ubuntu-resolute ubuntu-noble ubuntu-jammy almalinux-10 almalinux-9 debian-13 debian-12 postgres-ubuntu-2204 postgres-ubuntu-2604].freeze unless target_location.id == Location::GITHUB_RUNNERS_ID

    DB.ignore_duplicate_queries do
      target_image_names.each { |image_name| download_boot_image(image_name) }
    end

    update(location_id: target_location.id)
  end
end

# Table: vm_host
# Columns:
#  id                         | uuid                     | PRIMARY KEY
#  allocation_state           | allocation_state         | NOT NULL DEFAULT 'unprepared'::allocation_state
#  ip6                        | inet                     |
#  net6                       | cidr                     |
#  total_mem_gib              | integer                  |
#  total_sockets              | integer                  |
#  total_cores                | integer                  |
#  total_cpus                 | integer                  |
#  used_cores                 | integer                  | NOT NULL DEFAULT 0
#  ndp_needed                 | boolean                  | NOT NULL DEFAULT false
#  total_hugepages_1g         | integer                  | NOT NULL DEFAULT 0
#  used_hugepages_1g          | integer                  | NOT NULL DEFAULT 0
#  last_boot_id               | text                     |
#  created_at                 | timestamp with time zone | NOT NULL DEFAULT now()
#  data_center                | text                     |
#  arch                       | arch                     |
#  total_dies                 | integer                  |
#  os_version                 | text                     |
#  accepts_slices             | boolean                  | NOT NULL DEFAULT false
#  location_id                | uuid                     | NOT NULL
#  family                     | text                     | NOT NULL
#  score_offset               | double precision         | NOT NULL DEFAULT 0
#  project_id                 | uuid                     |
#  csum_guard_enabled         | boolean                  | NOT NULL DEFAULT false
#  ipv6_disabled              | boolean                  | NOT NULL DEFAULT false
#  veth_gro_enabled           | boolean                  | NOT NULL DEFAULT false
#  packet_loss_probe_peer_ids | uuid[]                   |
#  ktls_guard                 | smallint                 | NOT NULL DEFAULT 0
#  accepts_embers             | boolean                  | NOT NULL DEFAULT false
#  ember_restore_signature    | text                     |
# Indexes:
#  vm_host_pkey             | PRIMARY KEY btree (id)
#  vm_host_ip6_key          | UNIQUE btree (ip6)
#  vm_host_net6_key         | UNIQUE btree (net6)
#  vm_host_project_id_index | btree (project_id) WHERE project_id IS NOT NULL
# Check constraints:
#  core_allocation_limit       | (used_cores <= total_cores)
#  hugepages_allocation_limit  | (used_hugepages_1g <= total_hugepages_1g)
#  used_cores_above_zero       | (used_cores >= 0)
#  used_hugepages_non_negative | (used_hugepages_1g >= 0)
# Foreign key constraints:
#  vm_host_id_fkey          | (id) REFERENCES sshable(id)
#  vm_host_location_id_fkey | (location_id) REFERENCES location(id)
#  vm_host_project_id_fkey  | (project_id) REFERENCES project(id)
# Referenced By:
#  address               | address_routed_to_host_id_fkey        | (routed_to_host_id) REFERENCES vm_host(id)
#  assigned_host_address | assigned_host_address_host_id_fkey    | (host_id) REFERENCES vm_host(id)
#  boot_image            | boot_image_vm_host_id_fkey            | (vm_host_id) REFERENCES vm_host(id)
#  detachable_volume     | detachable_volume_vm_host_id_fkey     | (vm_host_id) REFERENCES vm_host(id)
#  ember_template_host   | ember_template_host_vm_host_id_fkey   | (vm_host_id) REFERENCES vm_host(id) ON DELETE CASCADE
#  gpu_partition         | gpu_partition_vm_host_id_fkey         | (vm_host_id) REFERENCES vm_host(id)
#  host_provider         | host_provider_id_fkey                 | (id) REFERENCES vm_host(id)
#  pci_device            | pci_device_vm_host_id_fkey            | (vm_host_id) REFERENCES vm_host(id)
#  remote_storage_server | remote_storage_server_vm_host_id_fkey | (vm_host_id) REFERENCES vm_host(id)
#  storage_device        | storage_device_vm_host_id_fkey        | (vm_host_id) REFERENCES vm_host(id)
#  vhost_block_backend   | vhost_block_backend_vm_host_id_fkey   | (vm_host_id) REFERENCES vm_host(id)
#  vm                    | vm_vm_host_id_fkey                    | (vm_host_id) REFERENCES vm_host(id)
#  vm_host_cpu           | vm_host_cpu_vm_host_id_fkey           | (vm_host_id) REFERENCES vm_host(id)
#  vm_host_inventory     | vm_host_inventory_id_fkey             | (id) REFERENCES vm_host(id) ON DELETE CASCADE
#  vm_host_slice         | vm_host_slice_vm_host_id_fkey         | (vm_host_id) REFERENCES vm_host(id)

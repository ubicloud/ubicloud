# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "../../common/lib/network"
require_relative "../../common/lib/runner_metrics_entry"

require "etc"
require "fileutils"
require "netaddr"
require "json"
require "openssl"
require "base64"
require "uri"
require "shellwords"
require_relative "vm_path"
require_relative "cloud_hypervisor"
require_relative "storage_volume"
require_relative "csum_guard_setup"
require_relative "veth_gro_setup"

class VmSetup
  Nic = Struct.new(:net6, :net4, :tap, :mac, :private_ipv4_gateway)

  RUNNER_METRICS_DISK_SERIAL = "ubicloud-metrics"
  # Pinned high so the NIC keeps its slot and its ens3 name.
  RUNNER_METRICS_DISK_PCI_SLOT = 30
  RUNNER_METRICS_AGENT_ROOT = "/opt/runner-metrics"
  NUMA_NODE_PREALLOC_THREADS = 16
  IB_MIN_QEMU_VERSION = "11.2"
  IOMMUFD_MIN_QEMU_VERSION = "11.1"
  IOMMUFD_MIN_KERNEL_VERSION = "6.19"

  def initialize(vm_name, hugepages: true, hypervisor: "ch", ch_version: nil, firmware_version: nil, append_serial_console: false, ib_devices: [], runner_metrics: false, numa_nodes: [])
    @vm_name = vm_name
    @ib_devices = ib_devices
    @numa_nodes = numa_nodes
    @hugepages = hugepages
    @hypervisor = hypervisor
    @ch_version = CloudHypervisor::Version[ch_version] || no_valid_ch_version
    @firmware_version = CloudHypervisor::Firmware[firmware_version] || no_valid_firmware_version
    @append_serial_console = append_serial_console
    @runner_metrics = runner_metrics
  end

  private def no_valid_ch_version
    raise("no valid cloud hypervisor version")
  end

  private def no_valid_firmware_version
    raise("no valid cloud hypervisor firmware version")
  end

  def vp
    @vp ||= VmPath.new(@vm_name)
  end

  def prep(unix_user, public_keys, nics, gua, ip4, local_ip4, max_vcpus, cpu_topology,
    mem_gib, ndp_needed, storage_params, storage_secrets, swap_size_bytes, pci_devices,
    boot_image, dns_ipv4, slice_name, cpu_percent_limit, cpu_burst_percent_limit,
    init_script, ipv6_disabled, gpu_partition_id)

    cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled: ipv6_disabled, ip4: ip4, init_script: init_script)
    network_thread = Thread.new do
      setup_networking(false, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: max_vcpus > 1)
    end
    storage_thread = Thread.new do
      storage(storage_params, storage_secrets, true)
    end
    [network_thread, storage_thread].each(&:join)
    hugepages(mem_gib)
    prepare_gpus(pci_devices, gpu_partition_id)
    install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    start_systemd_unit
    update_via_routes(nics)

    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def recreate_unpersisted(gua, ip4, local_ip4, nics, mem_gib, ndp_needed, storage_params,
    storage_secrets, dns_ipv4, pci_devices, slice_name, cpu_burst_percent_limit, gpu_partition_id, multiqueue:)

    setup_networking(true, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: multiqueue)
    hugepages(mem_gib)
    storage(storage_params, storage_secrets, false)
    prepare_gpus(pci_devices, gpu_partition_id)
    allow_iommufd(pci_devices)
    start_systemd_unit
    update_via_routes(nics)

    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def restart(slice_name, cpu_burst_percent_limit)
    restart_systemd_unit
    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def apply_storage_io_limits(storage_params)
    storage_params.each do |params|
      next unless params["boost_io_until_caught_up"]
      StorageVolume.new(@vm_name, params).apply_io_limits
    end
  end

  def reassign_ip6(unix_user, public_keys, nics, gua, ip4, local_ip4, max_vcpus, cpu_topology,
    mem_gib, ndp_needed, storage_params, storage_secrets, swap_size_bytes, pci_devices, boot_image,
    dns_ipv4, slice_name, cpu_percent_limit, cpu_burst_percent_limit, ipv6_disabled, init_script)

    cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled: ipv6_disabled, ip4: ip4, init_script: init_script)
    setup_networking(false, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: max_vcpus > 1)
    hugepages(mem_gib)
    storage(storage_params, storage_secrets, false)
    install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    start_systemd_unit
    update_via_routes(nics)
    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def setup_networking(skip_persisted, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue:)
    ip4 = nil if ip4.empty?
    guest_ephemeral, clover_ephemeral = subdivide_network(NetAddr.parse_net(gua))

    if !skip_persisted
      # Write out guest-delegated and clover infrastructure address
      # ranges, designed around non-floating IPv6 networks bound to the
      # host.
      vp.write_guest_ephemeral(guest_ephemeral.to_s)
      vp.write_clover_ephemeral(clover_ephemeral.to_s)

      if ip4
        vm_sub = NetAddr::IPv4Net.parse(ip4)
        vp.write_public_ipv4(vm_sub.to_s)
        unblock_ip4(ip4)
      end
    end

    interfaces(nics, multiqueue)
    setup_veths_6(guest_ephemeral, clover_ephemeral, gua, ndp_needed)
    setup_taps_6(gua, nics, dns_ipv4)
    routes4(ip4, local_ip4, nics)
    write_nftables_conf(ip4, local_ip4, gua, nics)
    forwarding
  end

  def unblock_ip4(ip4)
    ip_net = NetAddr::IPv4Net.parse(ip4).network.to_s
    filename = "/etc/nftables.d/#{@vm_name}.conf"
    temp_filename = "#{filename}.tmp"
    File.open(temp_filename, File::RDWR | File::CREAT) do |f|
      f.flock(File::LOCK_EX | File::LOCK_NB)
      f.puts(<<-NFTABLES)
#!/usr/sbin/nft -f
add element inet drop_unused_ip_packets allowed_ipv4_addresses { #{ip_net} }
      NFTABLES
      File.rename(temp_filename, filename)
    end

    reload_nftables
  end

  def block_ip4
    rm_if_exists("/etc/nftables.d/#{@vm_name}.conf")
    reload_nftables
  end

  def reload_nftables
    r "systemctl reload nftables"
  end

  # Delete all traces of the VM.
  def purge
    purge_network
    purge_without_network
    purge_user
  end

  def purge_network
    block_ip4

    begin
      r "ip", "netns", "del", @vm_name
    rescue CommandFail => ex
      raise unless /Cannot remove namespace file ".*": No such file or directory/.match?(ex.stderr)
    end
  end

  def purge_without_network
    service = vp.systemd_service
    rm_if_exists(service)
    rm_if_exists(service + ".d")
    rm_if_exists(vp.dnsmasq_service)
    rm_if_exists(vp.runner_metrics_service)
    rm_if_exists(vp.vcpu_pin_service)
    r "systemctl daemon-reload"
    rm_if_exists(vp.runner_metrics_disk)

    purge_storage
    purge_prep_stdin
    unmount_hugepages
  end

  # The prep unit's stdin holds the storage KEKs. The unit deletes it once
  # read, but remove any copy left by a prep that never ran, by a write cut
  # short before its rename, or by the old daemonizer, which kept it on disk.
  def purge_prep_stdin
    [
      "/dev/shm/prep_#{@vm_name}.stdin",
      "/home/rhizome/var/proc/prep_#{@vm_name}.stdin",
    ].each { |path| [path, "#{path}.tmp"].each { |p| rm_if_exists(p) } }
  end

  def purge_user
    begin
      r "deluser", "--remove-home", @vm_name
    rescue CommandFail => ex
      raise unless /The user `.*' does not exist./.match?(ex.stderr)
    end

    home = File.join("", "vm", @vm_name)
    rm_if_exists(home)
    sync_parent_dir(home)
  end

  def purge_storage
    # prep.json doesn't exist or is empty, nothing more to do
    return unless File.size?(vp.prep_json)

    storage_roots = []

    params = JSON.parse(File.read(vp.prep_json))

    if params["gpu_partition_id"]
      pci_devices = params.fetch("pci_devices", [])
      gpus = pci_devices.select { _1[0].end_with? ".0" }
      gpus.each { |pci_dev| bind_driver(pci_dev[0], "nvidia") }
    end

    params["storage_volumes"].reject { _1["read_only"] }.each { |params|
      volume = StorageVolume.new(@vm_name, params)
      volume.purge_vhost_backend
      storage_roots.append(volume.storage_root)
    }

    storage_roots.each { |path|
      rm_if_exists(path)
      sync_parent_dir(path, ignore_missing: true)
    }
  end

  def unmount_hugepages
    return unless @hugepages

    r "umount", vp.hugepages
  rescue CommandFail => ex
    raise unless /(no mount point specified)|(not mounted)|(No such file or directory)/.match?(ex.stderr)
  end

  def deactivate_gpu_partition
    return unless File.size?(vp.prep_json)

    params = JSON.parse(File.read(vp.prep_json))

    if (gpu_partition_id = params["gpu_partition_id"])
      r("/usr/bin/fmpm", "-d", gpu_partition_id.to_s, expect: [0, 238])
    end
  end

  def hugepages(mem_gib)
    return unless @hugepages
    return if hugepages_mounted?

    FileUtils.mkdir_p vp.hugepages
    FileUtils.chown @vm_name, @vm_name, vp.hugepages
    r "mount", "-t", "hugetlbfs", "-o", "uid=#{@vm_name},size=#{mem_gib}G", "nodev", vp.hugepages
  end

  def hugepages_mounted?
    r "mountpoint", "-q", vp.hugepages
    true
  rescue CommandFail
    false
  end

  def interfaces(nics, multiqueue)
    # We first delete the network namespace for idempotency. Instead
    # we could catch various exceptions for each command run, and if
    # the error message matches certain text, we could resume. But
    # the "ip link add" step generates the MAC addresses randomly,
    # which makes it unsuitable for error message matching. Deleting
    # and recreating the network namespace seems easier and safer.
    begin
      r "ip", "netns", "del", @vm_name
    rescue CommandFail => ex
      raise unless /Cannot remove namespace file ".*": No such file or directory/.match?(ex.stderr)
    end

    # After the above deletion, the vetho interface may still exist because the
    # namespace deletion does not handle related interface deletion
    # in an atomic way. The command returns success and the cleanup of the
    # vetho* interface may be done a little bit later. Here, we wait for the
    # interface to disappear before going ahead because the ip link add command
    # is not idempotent, either.
    5.times do
      if File.exist?("/sys/class/net/vetho#{@vm_name}")
        sleep 0.1
      else
        break
      end
    end

    r "ip", "netns", "add", @vm_name

    # A fresh netns has lo down, which makes the kernel silently drop
    # host-side test traffic to netns-local addresses (dnsmasq's listen
    # addresses): sendto succeeds, the packet vanishes, and nothing
    # shows in tcpdump.
    r "ip", "-n", @vm_name, "link", "set", "lo", "up"

    # Generate MAC addresses rather than letting Linux do it to avoid
    # a vexing bug whereby a freshly created link will, at least once,
    # spontaneously change its MAC address sometime soon after
    # creation, as caught by instrumenting reads of
    # /sys/class/net/vethi#{@vm_name}/address at two points in time.  The
    # result is a race condition that *sometimes* worked.
    r "ip", "link", "add", "vetho#{@vm_name}", "addr", gen_mac, "type", "veth", "peer", "name", "vethi#{@vm_name}", "addr", gen_mac, "netns", @vm_name
    # A no-op unless setup-veth-gro install has run on this host.
    VethGroSetup.maybe_enable_vm(@vm_name)
    nics.each do |nic|
      cmd = ["ip", "-n", @vm_name, "tuntap", "add", "dev", nic.tap, "mode", "tap", "user", @vm_name]
      cmd.push("multi_queue", "vnet_hdr") if multiqueue
      r(*cmd)
      r "ip", "-n", @vm_name, "addr", "replace", nic.private_ipv4_gateway, "dev", nic.tap
    end

    # A no-op unless setup-csum-guard install has run on this host. Once it
    # has, every tap gets the guard, not only the multiqueue ones created
    # with vnet_hdr: the VMM enables vnet_hdr itself when it opens a tap.
    CsumGuardSetup.maybe_attach_vm(@vm_name, nics.map(&:tap))
  end

  def subdivide_network(net)
    prefix = net.netmask.prefix_len + 1
    halved = net.resize(prefix)
    [halved, halved.next_sib]
  end

  def setup_veths_6(guest_ephemeral, clover_ephemeral, gua, ndp_needed)
    # Routing: from host to subordinate.
    vethi_ll = mac_to_ipv6_link_local(r("ip", "netns", "exec", @vm_name, "cat", "/sys/class/net/vethi#{@vm_name}/address").chomp)
    r "ip", "link", "set", "dev", "vetho#{@vm_name}", "up"
    r "ip", "route", "replace", gua, "via", vethi_ll, "dev", "vetho#{@vm_name}"

    if ndp_needed
      main_device = default_route_device(r("ip -j route"))
      r "ip", "-6", "neigh", "add", "proxy", guest_ephemeral.nth(2).to_s, "dev", main_device
      r "ip", "-6", "neigh", "add", "proxy", clover_ephemeral.nth(0).to_s, "dev", main_device
    end

    # Accept clover traffic within the namespace (don't just let it
    # enter a default routing loop via forwarding)
    r "ip", "-n", @vm_name, "addr", "replace", clover_ephemeral.to_s, "dev", "vethi#{@vm_name}"

    # Routing: from subordinate to host.
    vetho_ll = mac_to_ipv6_link_local(File.read("/sys/class/net/vetho#{@vm_name}/address").chomp)
    r "ip", "-n", @vm_name, "link", "set", "dev", "vethi#{@vm_name}", "up"
    r "ip", "-n", @vm_name, "route", "replace", "2000::/3", "via", vetho_ll, "dev", "vethi#{@vm_name}"
  end

  def setup_taps_6(gua, nics, dns_ipv4)
    # Write out guest-delegated and clover infrastructure address
    # ranges, designed around non-floating IPv6 networks bound to the
    # host.
    guest_ephemeral, _ = subdivide_network(NetAddr.parse_net(gua))

    # Allocate ::1 in the guest network for DHCPv6.
    guest_intrusion = guest_ephemeral.nth(1).to_s + "/" + guest_ephemeral.netmask.prefix_len.to_s
    nics.each do |nic|
      r "ip", "-n", @vm_name, "addr", "replace", guest_intrusion, "dev", nic.tap

      r "ip", "-n", @vm_name, "addr", "replace", dns_ipv4, "dev", nic.tap

      # Route ephemeral address to tap.
      r "ip", "-n", @vm_name, "link", "set", "dev", nic.tap, "up"
      r "ip", "-n", @vm_name, "route", "replace", guest_ephemeral.to_s, "via", mac_to_ipv6_link_local(nic.mac), "dev", nic.tap
      r "ip", "-n", @vm_name, "route", "del", guest_ephemeral.to_s, "dev", nic.tap

      # Route private subnet addresses to tap.
      ip6 = NetAddr::IPv6Net.parse(nic.net6)

      # Allocate ::1 in the guest network for DHCPv6.
      r "ip", "-n", @vm_name, "addr", "replace", "#{ip6.nth(1)}/#{ip6.netmask.prefix_len}", "dev", nic.tap, "noprefixroute"
      r "ip", "-n", @vm_name, "route", "replace", ip6.to_s, "via", mac_to_ipv6_link_local(nic.mac), "dev", nic.tap
    end

    r "ip", "-n", @vm_name, "addr", "replace", "fd00:0b1c:100d:5AFE:CE::", "dev", nics.first.tap
    r "ip", "-n", @vm_name, "addr", "replace", "fd00:0b1c:100d:53::", "dev", nics.first.tap
  end

  def routes4(ip4, ip4_local, nics)
    vm_sub = NetAddr::IPv4Net.parse(ip4) if ip4
    local_ip = NetAddr::IPv4Net.parse(ip4_local)
    vm = vm_sub.to_s if ip4
    vetho, vethi = [local_ip.network.to_s,
      local_ip.next_sib.network.to_s]

    r "ip", "addr", "replace", "#{vetho}/32", "dev", "vetho#{@vm_name}"
    r "ip", "route", "replace", vm, "dev", "vetho#{@vm_name}" if ip4
    r "echo 1 > :path", path: "/proc/sys/net/ipv4/conf/vetho#{@vm_name}/proxy_arp"

    r "ip", "-n", @vm_name, "addr", "replace", "#{vethi}/32", "dev", "vethi#{@vm_name}"
    # default?
    r "ip", "-n", @vm_name, "route", "replace", vetho, "dev", "vethi#{@vm_name}"

    nics.each do |nic|
      r "ip", "-n", @vm_name, "route", "replace", vm, "dev", nic.tap if ip4
      r "ip", "-n", @vm_name, "route", "replace", "default", "via", vetho, "dev", "vethi#{@vm_name}"

      inner = cmd("echo 1 > :path", path: "/proc/sys/net/ipv4/conf/vethi#{@vm_name}/proxy_arp")
      r "ip netns exec :vm bash -c :inner", vm: @vm_name, inner: inner
      inner = cmd("echo 1 > :path", path: "/proc/sys/net/ipv4/conf/#{nic.tap}/proxy_arp")
      r "ip netns exec :vm bash -c :inner", vm: @vm_name, inner: inner
    end
  end

  def update_via_routes(nics)
    return if NetAddr::IPv4Net.parse(nics.first.net4).netmask.prefix_len == 32

    # we create tap devices in "interfaces" function in this file. but
    # code execution happens faster than linux taking care of the device creation.
    # that's why by the time we reach this function, we need to check whether the
    # device is created or not and then proceed to modify the routes.
    success = false
    5.times do
      if r("ip -n :vm link | grep -E '^[0-9]+: nc[^:]+:' | grep -q 'state UP' && echo UP || echo DOWN", vm: @vm_name).chomp == "UP"
        success = true
        break
      end
      sleep 0.5
    end
    unless success
      raise "VM #{@vm_name} tap device not ready after 5 retries."
    end

    nics.each do |nic|
      local_ip4 = NetAddr::IPv4Net.parse(nic.net4)
      r "ip", "-n", @vm_name, "route", "replace", local_ip4.to_s, "via", local_ip4.nth(1).to_s, "dev", nic.tap unless local_ip4.netmask.prefix_len == 32
    end
  end

  def write_nftables_conf(ip4, local_ip4, gua, nics)
    config = build_nftables_config(gua, nics, ip4, local_ip4)
    vp.write_nftables_conf(config)
    apply_nftables
  end

  def generate_nat4_rules(ip4, private_ip, local_ip4)
    return unless ip4

    public_ipv4 = NetAddr::IPv4Net.parse(ip4).network.to_s
    private_ipv4_addr = NetAddr::IPv4Net.parse(private_ip)
    private_ipv4 = (private_ipv4_addr.netmask.prefix_len == 32) ? private_ipv4_addr.network.to_s : private_ipv4_addr.nth(1).to_s
    # dnsmasq sources its upstream IPv4 DNS queries from the vethi link
    # address, a 169.254.0.0/16 address that is not routable beyond the
    # host, so they must be NATed to the public address.
    vethi_ipv4 = NetAddr::IPv4Net.parse(local_ip4).next_sib.network.to_s
    <<~NAT4_RULES
    table ip nat {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ip daddr #{public_ipv4} dnat to #{private_ipv4}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr #{private_ipv4} ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to #{public_ipv4}
        ip saddr #{private_ipv4} ip daddr #{private_ipv4} snat to #{public_ipv4}
        ip saddr #{vethi_ipv4} udp dport 53 snat to #{public_ipv4}
        ip saddr #{vethi_ipv4} tcp dport 53 snat to #{public_ipv4}
      }
    }
    NAT4_RULES
  end

  def generate_ip4_filter_rules(nics, ip4)
    ips = nics.map(&:net4).push(ip4).join(", ")
    macs = nics.map(&:mac).join(", ")
    "ether saddr {#{macs}} ip saddr != {#{ips}} drop"
  end

  def generate_dhcp_filter_rule
    "oifname vethi#{@vm_name} udp sport { 67, 68 } udp dport { 67, 68 } drop"
  end

  def generate_ip6_public_filter(nic_first, guest_ephemeral)
    "ether saddr #{nic_first.mac} ip6 saddr != {#{guest_ephemeral},#{nic_first.net6},#{mac_to_ipv6_link_local(nic_first.mac)}} drop"
  end

  def generate_ip6_private_filter_rules(nics)
    nics.map { "ether saddr #{_1.mac} ip6 saddr != #{_1.net6} drop" }.join("\n")
  end

  def build_nftables_config(gua, nics, ip4, local_ip4)
    guest_ephemeral = subdivide_network(NetAddr.parse_net(gua)).first
    <<~NFTABLES_CONF
      table ip raw {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          # allow dhcp
          udp sport 68 udp dport 67 accept
          udp sport 67 udp dport 68 accept

          # avoid ip4 spoofing
          #{generate_ip4_filter_rules(nics, ip4)}
        }
        chain postrouting {
          type filter hook postrouting priority raw; policy accept;
          # avoid dhcp ports to be used for spoofing
          #{generate_dhcp_filter_rule}
        }
      }
      table ip6 raw {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          # avoid ip6 spoofing
          #{generate_ip6_public_filter(nics.first, guest_ephemeral)}
          #{generate_ip6_private_filter_rules(nics[1..])}
        }
      }

      table ip6 nat_metadata_endpoint {
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          ip6 daddr FD00:0B1C:100D:5AFE:CE:: tcp dport 80 dnat to [FD00:0B1C:100D:5AFE:CE::]:8080
        }
      }

      # NAT4 rules
      #{generate_nat4_rules(ip4, nics.first.net4, local_ip4)}
      table inet fw_table {
        chain forward_ingress {
          type filter hook forward priority filter; policy drop;
          ip saddr 0.0.0.0/0 tcp dport 22 ip daddr #{nics.first.net4} ct state established,related,new counter accept
          ip saddr #{nics.first.net4} tcp sport 22 ct state established,related counter accept
        }
      }
    NFTABLES_CONF
  end

  def apply_nftables
    r "ip", "netns", "exec", @vm_name, "nft", "flush", "ruleset"
    r "ip", "netns", "exec", @vm_name, "nft", "-f", vp.nftables_conf
  end

  def cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled:, ip4: nil, init_script: nil)
    vp.write_yaml_meta_data({"instance-id" => @vm_name, "local-hostname" => @vm_name})

    guest_network = subdivide_network(NetAddr.parse_net(gua)).first unless ipv6_disabled
    guest_network_dhcp = "dhcp-range=#{guest_network.nth(2)},#{guest_network.nth(2)},#{guest_network.netmask.prefix_len}" unless ipv6_disabled
    private_ip_dhcp = nics.map do |nic|
      vm_sub_6 = NetAddr::IPv6Net.parse(nic.net6)
      vm_net4 = NetAddr::IPv4Net.parse(nic.net4)
      vm_sub_4 = (vm_net4.netmask.prefix_len == 32) ? vm_net4.nth(0) : vm_net4.nth(1)
      <<DHCP
dhcp-host=#{nic.mac},id:*,#{vm_sub_4}
dhcp-range=#{nic.tap},#{vm_sub_4},#{vm_sub_4},6h
dhcp-range=#{nic.tap},#{vm_sub_6.nth(2)},#{vm_sub_6.nth(2)},#{vm_sub_6.netmask.prefix_len}
DHCP
    end.join("\n")

    raparams = nics.map { "ra-param=#{_1.tap}" }.join("\n")
    interfaces = nics.map { "interface=#{_1.tap}" }.join("\n")
    dnsmasq_address_ip6 = NetAddr::IPv6.parse("fd00:0b1c:100d:53::")
    runner_config = if boot_image.include?("github")
      <<~ADDRESSES
      address=/ubicloudhostplaceholder.blob.core.windows.net/#{nics.first.net4.split("/").first}
      address=/.docker.io/::
      ADDRESSES
    else
      ""
    end
    # The 1400 MTU leaves room for the IPsec encapsulation of private
    # subnet traffic.  Runner NICs have no IPsec tunnels, so runners use
    # the full uplink MTU for IPv4, as they already do for IPv6 via RA.
    mtu = boot_image.include?("github") ? 1500 : 1400
    ip_config = if ipv6_disabled
      <<~IP6_CONFIG
all-servers
server=8.8.8.8
server=1.1.1.1
server=/github.com/8.8.8.8
dhcp-option=6,#{dns_ipv4}
listen-address=#{dns_ipv4}
dhcp-option=54,#{dns_ipv4}
      IP6_CONFIG
    else
      # all-servers: forward each query to every listed upstream and use
      # the first answer, so resolution survives the loss of either IP
      # family or either provider.  The IPv4 upstream is reachable only
      # through the port-53 SNAT to the VM's public IPv4 (see
      # generate_nat4_rules), so IPv4-less VMs list two IPv6 upstreams.
      dns_servers, github_dns_servers = if ip4.nil? || ip4.empty?
        [["2001:4860:4860::8888", "2606:4700:4700::1111"], ["2001:4860:4860::8888"]]
      else
        [["8.8.8.8", "2606:4700:4700::1111"], ["8.8.8.8", "2001:4860:4860::8888"]]
      end
      <<~IP4_CONFIG
dhcp-range=#{guest_network.nth(2)},#{guest_network.nth(2)},#{guest_network.netmask.prefix_len}
all-servers
#{dns_servers.map { "server=#{_1}" }.join("\n")}
#{github_dns_servers.map { "server=/github.com/#{_1}" }.join("\n")}
dhcp-option=6,#{dns_ipv4}
listen-address=#{dns_ipv4}
dhcp-option=54,#{dns_ipv4}
dhcp-option=option6:dns-server,#{dnsmasq_address_ip6}
listen-address=#{dnsmasq_address_ip6}
      IP4_CONFIG
    end
    vp.write_dnsmasq_conf(<<DNSMASQ_CONF)
pid-file=
leasefile-ro
enable-ra
dhcp-authoritative
domain-needed
bogus-priv
no-resolv
#{runner_config}
bind-interfaces
dhcp-option=26,#{mtu}
dns-forward-max=10000
#{raparams}
#{interfaces}
#{guest_network_dhcp || ""}
#{private_ip_dhcp}
#{ip_config}
DNSMASQ_CONF

    ethernets = nics.to_h do |nic|
      ["enx" + nic.mac.tr(":", "").downcase,
        {"match" => {"macaddress" => nic.mac}, "dhcp6" => true, "dhcp4" => true}]
    end
    # Cloud-init uses Python's PyYAML which defaults to YAML 1.1, where
    # all-numeric colon-separated values like "12:40:37:27:57:41" are
    # parsed as sexagesimal (base-60) integers.  Ruby's Psych does not
    # quote these because YAML 1.2 has no sexagesimal type.  Force
    # double-quoting on MAC addresses to prevent misinterpretation.
    nc = YAML.dump({"version" => 2, "ethernets" => ethernets}, line_width: -1)
    nics.each { |nic| nc.gsub!(/: #{Regexp.escape(nic.mac)}$/, ": \"#{nic.mac}\"") }
    vp.write_network_config(nc)

    write_user_data(unix_user, public_keys, swap_size_bytes, boot_image, init_script: init_script)

    rm_if_exists(vp.cloudinit_img)
    r "mkdosfs", "-n", "CIDATA", "-C", vp.cloudinit_img, "128"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.user_data, "::"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.meta_data, "::"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.network_config, "::"
    FileUtils.chown @vm_name, @vm_name, vp.cloudinit_img
  end

  def write_user_data(unix_user, public_keys, swap_size_bytes, boot_image, init_script: nil)
    runcmd = [%w[systemctl daemon-reload].freeze.shelljoin]
    runcmd.concat(install_commands(boot_image))
    runcmd << init_script if init_script

    bootcmd = nft_bootcmd
    bootcmd = bootcmd.map { "command -v nft > /dev/null && #{_1}" } if installs_nftables?(boot_image)

    config = {
      "users" => [{
        "name" => unix_user,
        "sudo" => "ALL=(ALL) NOPASSWD:ALL",
        "shell" => "/bin/bash",
        "ssh_authorized_keys" => public_keys,
      }],
      "ssh_pwauth" => false,
      "ssh_genkeytypes" => ["ed25519"],
      "ssh_quiet_keygen" => true,
      "runcmd" => runcmd,
      "bootcmd" => bootcmd,
    }

    if swap_size_bytes
      fail "BUG: swap_size_bytes must be an integer" unless swap_size_bytes.instance_of?(Integer)
      config["swap"] = {"filename" => "/swapfile", "size" => swap_size_bytes}
    end

    vp.write_yaml_user_data(config, prefix: "#cloud-config")
  end

  private def installs_nftables?(boot_image)
    boot_image.include?("almalinux") || boot_image.include?("debian")
  end

  private def install_commands(boot_image)
    if boot_image.include?("almalinux")
      [%w[dnf install -y nftables].freeze.shelljoin] + nft_bootcmd
    elsif boot_image.include?("debian")
      [%w[apt-get update].freeze.shelljoin, %w[apt-get install -y nftables].freeze.shelljoin] + nft_bootcmd
    else
      []
    end
  end

  private def nft_bootcmd
    [
      %w[nft add table ip6 filter].freeze,
      %w[nft add chain ip6 filter output { type filter hook output priority 0 ; }].freeze,
      %w[nft add rule ip6 filter output ip6 daddr fd00:0b1c:100d:5AFE::/64 meta skuid != 0 tcp flags syn reject with tcp reset].freeze,
    ].map(&:shelljoin)
  end

  def storage(storage_params, storage_secrets, prep)
    storage_params.reject { _1["read_only"] }.map { |params|
      device_id = params["device_id"]
      key_wrapping_secrets = storage_secrets[device_id]
      storage_volume = StorageVolume.new(@vm_name, params)
      storage_volume.prep(key_wrapping_secrets) if prep
      storage_volume.start(key_wrapping_secrets)
    }
  end

  # Unnecessary if host has this set before creating the netns, but
  # harmless and fast enough to double up.
  def forwarding
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv6.conf.all.forwarding=1")
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv4.conf.all.forwarding=1")
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv4.ip_forward=1")
  end

  def prepare_gpus(pci_devices, gpu_partition_id)
    gpus = pci_devices.select { |bdf, _| bdf.end_with?(".0") }

    gpus.each { |bdf, _| File.write("/sys/bus/pci/devices/0000:#{bdf}/reset", "1") }

    if gpu_partition_id
      r("/usr/bin/fmpm", "-a", gpu_partition_id.to_s, expect: [0, 239])
      gpus.each { |bdf, _| bind_driver(bdf, "vfio-pci") }
    end

    (gpus + @ib_devices).map { |_, iommu_group| iommu_group }.uniq.each { |iommu_group| chown_vfio(iommu_group) }
  end

  def allow_iommufd(pci_devices)
    return unless iommufd?(pci_devices)

    File.chown(nil, Etc.getgrnam("kvm").gid, "/dev/iommu")
    (pci_devices + @ib_devices).each { |bdf, _| chown_vfio_device(bdf) }
  end

  def iommufd?(pci_devices)
    @hypervisor == "qemu" && !pci_devices.empty? &&
      qemu_version >= Gem::Version.new(IOMMUFD_MIN_QEMU_VERSION) &&
      kernel_version >= Gem::Version.new(IOMMUFD_MIN_KERNEL_VERSION)
  end

  def install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    fail "BUG" if /["'\s]/.match?(cpu_topology)

    tapnames = nics.map { "-i #{_1.tap}" }.join(" ")

    vp.write_dnsmasq_service <<DNSMASQ_SERVICE
[Unit]
Description=A lightweight DHCP and caching DNS server
After=network.target

[Service]
Slice=#{slice_name}
NetworkNamespacePath=/var/run/netns/#{@vm_name}
Type=simple
ExecStartPre=/usr/local/sbin/dnsmasq --test
ExecStart=/usr/local/sbin/dnsmasq -k -h -C /vm/#{@vm_name}/dnsmasq.conf --log-debug #{tapnames} --user=#{@vm_name} --group=#{@vm_name}
ExecReload=/bin/kill -HUP $MAINPID
ProtectSystem=strict
PrivateDevices=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectHome=yes
NoNewPrivileges=yes
ReadOnlyPaths=/
DNSMASQ_SERVICE

    storage_volumes = storage_params.map { |params| StorageVolume.new(@vm_name, params) }
    writable_volumes = storage_volumes.reject(&:read_only)

    vhost_user_block_services = writable_volumes.filter_map { |volume| volume.vhost_user_block_service }
    vhost_user_block_after = vhost_user_block_services.map { |s| "After=#{s}" }.join("\n")
    vhost_user_block_requires = vhost_user_block_services.map { |s| "Requires=#{s}" }.join("\n")

    # PCI passthrough requires locking guest memory. Set MEMLOCK to vm memory
    # with ~25% headroom to cover overhead and prevent QEMU startup failures.
    limit_memlock = pci_devices.empty? ? "" : "LimitMEMLOCK=#{(mem_gib * 1.25 * 1073741824).to_i}"
    cpu_quota = (cpu_percent_limit == 0) ? "" : "CPUQuota=#{cpu_percent_limit}%"

    runner_metrics_wants = if runner_metrics?
      install_runner_metrics_agent
      "Wants=#{@vm_name}-metrics.service"
    end

    vcpu_pin_wants = unless @numa_nodes.empty?
      install_vcpu_pin_service
      "Wants=#{@vm_name}-vcpu-pin.service"
    end

    vm_header = <<~VM_HEADER
      [Unit]
      Description=#{@vm_name}
      After=network.target
      #{vhost_user_block_after}
      After=#{@vm_name}-dnsmasq.service
      #{vhost_user_block_requires}
      Wants=#{@vm_name}-dnsmasq.service
      #{runner_metrics_wants}
      #{vcpu_pin_wants}
    VM_HEADER

    vm_footer = <<~VM_FOOTER
      Restart=no
      User=#{@vm_name}
      Group=#{@vm_name}

      LimitNOFILE=500000
      #{limit_memlock}
      #{cpu_quota}
    VM_FOOTER

    vm_service_builder = case @hypervisor
    when "ch"
      method(:build_ch_service)
    when "qemu"
      method(:build_qemu_service)
    else
      fail "unsupported hypervisor #{@hypervisor}"
    end

    vm_service = vm_service_builder.call(
      header: vm_header,
      footer: vm_footer,
      slice_name: slice_name,
      mem_gib: mem_gib,
      max_vcpus: max_vcpus,
      cpu_topology: cpu_topology,
      storage_volumes: storage_volumes,
      storage_params: storage_params,
      nics: nics,
      pci_devices: pci_devices,
      boot_image: boot_image,
    )

    allow_iommufd(pci_devices)
    vp.write_systemd_service(vm_service)

    r "systemctl daemon-reload"
  end

  # Cloud Hypervisor before 53 can't pin the metrics disk's PCI slot.
  def runner_metrics?
    @runner_metrics && @hypervisor == "ch" && Gem::Version.new(@ch_version.version) >= Gem::Version.new("53")
  end

  # The agent runs as a user of its own with a read-only handle to the metrics
  # disk, and writes to a directory only it and rhizome can access. It runs
  # from a copy, as it can't read the rhizome home.
  def install_runner_metrics_agent
    {
      "host/bin/runner-metrics-agent" => 0o755,
      "host/lib/runner_metrics_agent.rb" => 0o644,
      "common/lib/runner_metrics_entry.rb" => 0o644,
    }.each do |path, perm|
      dest = File.join(RUNNER_METRICS_AGENT_ROOT, path)
      FileUtils.mkdir_p(File.dirname(dest))
      safe_write_to_file(dest, File.read(File.join(__dir__, "..", "..", path)), perm: perm)
    end

    FileUtils.mkdir_p(File.dirname(vp.runner_metrics_disk))
    FileUtils.touch(vp.runner_metrics_disk)
    FileUtils.chown(@vm_name, @vm_name, vp.runner_metrics_disk)
    FileUtils.chmod(0o600, vp.runner_metrics_disk)

    vp.write_runner_metrics_service <<RUNNER_METRICS_SERVICE
[Unit]
Description=Runner metrics agent for #{@vm_name}
After=#{@vm_name}.service
BindsTo=#{@vm_name}.service
PartOf=#{@vm_name}.service
CollectMode=inactive-or-failed

[Service]
DynamicUser=yes
OpenFile=#{vp.runner_metrics_disk}:metrics-disk:read-only
RuntimeDirectory=runner-metrics/#{@vm_name}
RuntimeDirectoryMode=0770
ExecStartPre=+/usr/bin/setfacl -m u:rhizome:rwx,d:u:rhizome:rw #{vp.runner_metrics_dir}
ExecStart=#{RUNNER_METRICS_AGENT_ROOT}/host/bin/runner-metrics-agent #{vp.runner_metrics_dir}
MemoryMax=64M
CPUQuota=10%
ProtectHome=yes
ProtectProc=invisible
PrivateNetwork=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RUNNER_METRICS_SERVICE
  end

  def install_vcpu_pin_service
    bin = File.expand_path("../bin/pin-vm-vcpus", __dir__)
    cpus = @numa_nodes.flat_map { |node| node.fetch("cpus") }

    vp.write_vcpu_pin_service <<VCPU_PIN_SERVICE
[Unit]
Description=Pin the vCPUs of #{@vm_name} to their host cpus
After=#{@vm_name}.service
BindsTo=#{@vm_name}.service
PartOf=#{@vm_name}.service
CollectMode=inactive-or-failed

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=10min
ExecStart=#{bin} #{@vm_name} #{cpus.join(",")}
VCPU_PIN_SERVICE
  end

  def enable_bursting(slice_name, cpu_burst_percent_limit)
    # Convert cpu_burst_percent limit to a usec value. This is the additional quota every
    # 100,000 use that the VM is occasionally allowed to burst to.
    cpu_burst_limit = cpu_burst_percent_limit * 1000

    cpu_max_burst_path = File.join("/sys/fs/cgroup", slice_name, "#{@vm_name}.service", "cpu.max.burst")

    File.write(cpu_max_burst_path, cpu_burst_limit.to_s)
  end

  def start_systemd_unit
    r "systemctl", "start", @vm_name
  end

  def restart_systemd_unit
    r "systemctl", "restart", @vm_name
  end

  def build_ch_service(header:, footer:, slice_name:, mem_gib:, max_vcpus:, cpu_topology:, storage_volumes:, storage_params:, nics:, pci_devices:, boot_image:)
    disk_params = storage_volumes.map { |volume|
      if volume.read_only
        "path=#{volume.image_path},readonly=on"
      else
        "vhost_user=true,socket=#{volume.vhost_sock},num_queues=#{volume.num_queues},queue_size=#{volume.queue_size}"
      end
    }
    disk_params << "path=#{vp.cloudinit_img}"

    # Zeroed on start, so the guest can't leave an image header to be probed.
    metrics_disk_lines = ""
    if runner_metrics?
      disk_params << "path=#{vp.runner_metrics_disk},serial=#{RUNNER_METRICS_DISK_SERIAL},image_type=raw,pci_device_id=#{RUNNER_METRICS_DISK_PCI_SLOT}"
      metrics_disk_lines = <<~METRICS_DISK
        ExecStartPre=/usr/bin/truncate -s 0 #{vp.runner_metrics_disk}
        ExecStartPre=/usr/bin/truncate -s #{RunnerMetricsEntry::RING_SIZE} #{vp.runner_metrics_disk}
      METRICS_DISK
    end

    disk_args =
      if Gem::Version.new(@ch_version.version) >= Gem::Version.new("36")
        "--disk #{disk_params.join(" ")}"
      else
        disk_params.map { |x| "--disk #{x}" }.join(" ")
      end

    # AlmaLinux 10 VMs drop DHCPv6 replies if virtio checksum offload is enabled
    net_offload_params = ",offload_tso=off,offload_ufo=off,offload_csum=off" if boot_image == "almalinux-10"
    net_params = nics.map { "--net mac=#{_1.mac},tap=#{_1.tap},ip=,mask=,num_queues=#{max_vcpus * 2 + 1}#{net_offload_params}" }
    pci_device_params =
      if pci_devices.empty?
        nil
      elsif Gem::Version.new(@ch_version.version) >= Gem::Version.new("36")
        "--device #{pci_devices.map { |dev| "path=/sys/bus/pci/devices/0000:#{dev[0]}/" }.join(" ")}"
      else
        pci_devices.map { |dev| "--device path=/sys/bus/pci/devices/0000:#{dev[0]}/" }.join(" ")
      end

    serial_arg, serial_output = if @append_serial_console
      ["--console off --serial tty", "StandardOutput=append:#{vp.serial_log}\nStandardError=journal\n"]
    else
      ["--console off --serial file=#{vp.serial_log}", ""]
    end

    exec_start_cmd = [
      "#{@ch_version.bin} -v",
      "--api-socket path=#{vp.ch_api_sock}",
      "--kernel #{@firmware_version.path}",
      disk_args,
      serial_arg,
      "--cpus boot=#{max_vcpus},topology=#{cpu_topology}",
      "--memory size=#{mem_gib}G,#{@hugepages ? "hugepages=on,hugepage_size=1G" : "shared=on"}",
      net_params.join(" "),
      pci_device_params,
    ].compact.join(" \\\n")

    <<~SERVICE
  #{header}
  [Service]
  Slice=#{slice_name}
  NetworkNamespacePath=/var/run/netns/#{@vm_name}
  #{serial_output}#{metrics_disk_lines}ExecStartPre=/usr/bin/rm -f #{vp.ch_api_sock}

  ExecStart=#{exec_start_cmd}

  #{footer}
    SERVICE
  end

  def build_qemu_service(header:, footer:, slice_name:, mem_gib:, max_vcpus:, cpu_topology:, storage_volumes:, storage_params:, nics:, pci_devices:, boot_image:)
    disk_parts = storage_volumes.each_with_index.flat_map do |vol, i|
      if vol.read_only
        [
          "-drive if=none,file=#{vol.image_path},format=raw,readonly=on,id=disk#{i}",
          "-device virtio-blk-pci,drive=disk#{i},romfile=",
        ]
      else
        [
          "-chardev socket,id=vhostblk#{i},path=#{vol.vhost_sock},server=off",
          "-device vhost-user-blk-pci,chardev=vhostblk#{i},num-queues=#{vol.num_queues},queue-size=#{vol.queue_size},romfile=",
        ]
      end
    end
    disk_parts += [
      "-drive if=none,file=#{vp.cloudinit_img},format=raw,readonly=on,id=cidrive",
      "-device virtio-blk-pci,drive=cidrive,romfile=",
    ]

    mem_parts =
      if !@numa_nodes.empty?
        fail "BUG: guest NUMA nodes need hugepages" unless @hugepages
        qemu_numa_parts(mem_gib)
      elsif @hugepages
        size = "#{mem_gib}G"
        [
          "-object memory-backend-memfd,id=mem0,size=#{size},hugetlb=on,hugetlbsize=1G,prealloc=on,share=on",
          "-numa node,memdev=mem0",
          "-m #{size}",
        ]
      else
        ["-m #{mem_gib}G"]
      end

    cpu_parts = [
      qemu_smp(cpu_topology, max_vcpus),
      qemu_cpu,
      "-enable-kvm",
      "-machine accel=kvm,type=q35",
    ]

    # QEMU's queues counts queue pairs, and tap devices allow at most 256 queues
    net_queue_pairs = [max_vcpus, 256].min
    net_parts = nics.each_with_index.flat_map { |nic, i|
      [
        "-netdev tap,id=net#{i},ifname=#{nic.tap},script=no,downscript=no,queues=#{net_queue_pairs},vhost=on",
        "-device virtio-net-pci,mac=#{nic.mac},netdev=net#{i},mq=on,romfile=",
      ]
    }

    unpaired = @ib_devices.reject { |_, _, gpu_group| pci_devices.any? { |_, g| g == gpu_group } }
    fail "BUG: no GPU for #{unpaired.map(&:first).join(", ")}" unless unpaired.empty?

    check_qemu_version_for_ib unless @ib_devices.empty?
    use_iommufd = iommufd?(pci_devices)
    iommufd_parts = use_iommufd ? ["-object iommufd,id=iommufd0"] : []
    vfio_options = "#{",rombar=0" unless @ib_devices.empty?}#{",iommufd=iommufd0" if use_iommufd}"

    guest_node_by_slot = @numa_nodes.each_with_index.flat_map { |node, guest_node| node.fetch("pci_devices").map { |slot| [slot, guest_node] } }.to_h
    expander_parts = @numa_nodes.each_index.map { |guest_node| "-device pxb-pcie,id=pxb#{guest_node},bus_nr=#{64 * (guest_node + 1)},numa_node=#{guest_node},bus=pcie.0" }

    pci_parts = pci_devices.map.with_index(1) do |(bdf, iommu_group), i|
      bus = (guest_node = guest_node_by_slot[bdf]) ? "pxb#{guest_node}" : "pcie.0"
      root_port = "-device pcie-root-port,id=rp#{i},slot=#{i},chassis=#{i},bus=#{bus},hotplug=off"
      nics = @ib_devices.select { |_, _, gpu_group| gpu_group == iommu_group }
      if nics.empty?
        [root_port, "-device vfio-pci,host=0000:#{bdf},bus=rp#{i},addr=0x0#{vfio_options}"]
      else
        ports = [bdf, *nics.map(&:first)].flat_map.with_index do |device, port|
          [
            "-device pcie-downstream-port,id=dp#{i}-#{port},slot=#{port},chassis=#{100 + i},bus=up#{i},addr=0x#{port},hotplug=off,speed=64,width=16",
            "-device vfio-pci,host=0000:#{device},bus=dp#{i}-#{port},addr=0x0#{vfio_options}",
          ]
        end
        ["#{root_port},speed=32,width=16", "-device pcie-upstream-port,id=up#{i},bus=rp#{i},speed=32,width=16", *ports]
      end
    end.flatten

    serial_parts = [
      "-serial file:#{vp.serial_log}",
      "-display none",
      "-vga none",
    ]

    monitor_parts = [
      "-qmp unix:#{vp.qmp_sock},server=on,wait=off",
    ]

    kernel_parts = [
      "-bios /opt/fw/QEMU.fd",
    ]

    <<~SERVICE
  #{header}
  [Service]
  Slice=#{slice_name}
  NetworkNamespacePath=/var/run/netns/#{@vm_name}

  ExecStart=#{qemu_binary} \\
  #{(kernel_parts + mem_parts + cpu_parts + disk_parts + net_parts + iommufd_parts + expander_parts + pci_parts + serial_parts + monitor_parts).join(" \\\n")}

  KillSignal=SIGTERM
  TimeoutStopSec=30s

  #{footer}
    SERVICE
  end

  def qemu_binary
    "qemu-system-#{Arch.render(x64: "x86_64", arm64: "aarch64")}"
  end

  def check_qemu_version_for_ib
    fail "VMs with InfiniBand need QEMU #{IB_MIN_QEMU_VERSION} or later, but the host has #{qemu_version}" if qemu_version < Gem::Version.new(IB_MIN_QEMU_VERSION)
  end

  def qemu_version
    @qemu_version ||= Gem::Version.new(r(qemu_binary, "--version")[/version (\d+(\.\d+)+)/, 1])
  end

  def kernel_version
    @kernel_version ||= Gem::Version.new(r("uname -r")[/\A\d+\.\d+/])
  end

  def qemu_numa_parts(mem_gib)
    objects = @numa_nodes.each_with_index.flat_map do |node, guest_node|
      host_node = node.fetch("host_node")
      [
        "-object thread-context,id=tc#{guest_node},node-affinity=#{host_node}",
        "-object memory-backend-memfd,id=mem#{guest_node},size=#{node.fetch("mem_gib")}G,hugetlb=on,hugetlbsize=1G,prealloc=on,share=on," \
          "host-nodes=#{host_node},policy=bind,prealloc-threads=#{NUMA_NODE_PREALLOC_THREADS},prealloc-context=tc#{guest_node}",
      ]
    end
    nodes = @numa_nodes.each_index.map { |guest_node| "-numa node,nodeid=#{guest_node},memdev=mem#{guest_node}" }
    cpus = @numa_nodes.each_index.map { |guest_node| "-numa cpu,node-id=#{guest_node},socket-id=#{guest_node}" }
    distances = @numa_nodes.each_index.to_a.combination(2).map do |src, dst|
      "-numa dist,src=#{src},dst=#{dst},val=#{host_numa_distance(@numa_nodes[src].fetch("host_node"), @numa_nodes[dst].fetch("host_node"))}"
    end

    objects + nodes + cpus + distances + ["-m #{mem_gib}G"]
  end

  def host_numa_distance(from, to)
    File.read("/sys/devices/system/node/node#{from}/distance").split.fetch(to).to_i
  end

  def qemu_smp(cpu_topology, max_vcpus)
    t, c, d, p = cpu_topology.split(":").map(&:to_i)
    product = t * c * d * p

    if product != max_vcpus
      warn "Warning: max_vcpus=#{max_vcpus} does not match topology product=#{product}"
    end

    "-smp cpus=#{max_vcpus},maxcpus=#{max_vcpus},threads=#{t},cores=#{c},dies=#{d},sockets=#{p}"
  end

  def qemu_cpu
    (cpu_vendor == "AuthenticAMD") ? "-cpu host,topoext=on" : "-cpu host"
  end

  def cpu_vendor
    r("/usr/bin/lscpu | grep -m1 \"Vendor ID\" | cut -d: -f2").strip
  end

  def bind_driver(bdf_short, driver)
    bdf = "0000:#{bdf_short}"
    dev = "/sys/bus/pci/devices/#{bdf}"

    return if current_driver(dev) == driver

    File.write("#{dev}/driver_override", driver)
    File.write("#{dev}/driver/unbind", bdf) if File.symlink?("#{dev}/driver")
    File.write("/sys/bus/pci/drivers_probe", bdf)

    actual = current_driver(dev)
    unless actual == driver
      raise "bind failed: #{bdf} bound to #{actual || "nothing"}, expected #{driver}"
    end
  end

  def current_driver(dev)
    File.basename(File.readlink("#{dev}/driver"))
  rescue Errno::ENOENT
    nil
  end

  def chown_vfio(iommu_group)
    uid = Etc.getpwnam(@vm_name).uid
    gid = Etc.getgrnam(@vm_name).gid
    File.chown(uid, gid, "/sys/kernel/iommu_groups/#{iommu_group}", "/dev/vfio/#{iommu_group}")
  end

  def chown_vfio_device(bdf)
    name = Dir.children("/sys/bus/pci/devices/0000:#{bdf}/vfio-dev").first
    File.chown(Etc.getpwnam(@vm_name).uid, Etc.getgrnam(@vm_name).gid, "/dev/vfio/devices/#{name}")
  end
end

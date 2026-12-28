# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../model/address"

RSpec.describe VmHost do
  subject(:vm_host) {
    create_vm_host(net6: NetAddr.parse_net("2a01:4f9:2b:35a::/64"), ip6: NetAddr.parse_ip("2a01:4f9:2b:35a::2"))
  }

  let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate} }
  let(:ssh_session) { session[:ssh_session] }

  let(:provider_api) {
    HostProvider.create do
      it.id = vm_host.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    vm_host.provider.api
  }

  it "does not expose an adder for vhost block backends" do
    expect(vm_host).not_to respond_to(:add_vhost_block_backend)
  end

  it "lists only Vm::HostNexus labels as down strand labels" do
    expect(VmHost::DOWN_STRAND_LABELS.map(&:to_sym) - Prog::Vm::HostNexus.labels).to eq []
  end

  it "lists only paged kernel taint flags as hardware flags" do
    expect(VmHost::KERNEL_TAINT_HARDWARE_FLAGS - VmHost::KERNEL_TAINT_PAGE_FLAGS.keys).to eq []
  end

  describe "#ip6_random_vm_network" do
    it "can generate random ipv6 subnets" do
      expect(vm_host.ip6_random_vm_network.contains(vm_host.ip6)).to be false
    end

    it "tries to get another random network if the proposal matches the reserved nework" do
      vm_host.id = nil
      expect(SecureRandom).to receive(:random_number).and_return(0)
      expect(SecureRandom).to receive(:random_number).and_call_original
      expect(vm_host.ip6_random_vm_network.to_s).not_to eq(vm_host.ip6_reserved_network)
    end

    it "can generate ipv6 for hosts with smaller than /64 prefix with two bytes" do
      vm_host.net6 = NetAddr.parse_net("2a01:4f9:2b:35a::/68")
      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(5)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("2a01:4f9:2b:35a:0:4000:0:0/83")

      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(2)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("2a01:4f9:2b:35a:0:2000:0:0/83")

      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(2**16 - 1)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("2a01:4f9:2b:35a:fff:e000::/83")
    end

    it "can generate the mask properly" do
      vm_host.net6 = NetAddr.parse_net("::/64")
      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(5001)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("::1388:0:0:0/79")
      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(2)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("::2:0:0:0/79")
      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(2**16 - 1)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("::fffe:0:0:0/79")
      expect(SecureRandom).to receive(:random_number).with(2...2**16).and_return(2**15)
      expect(vm_host.ip6_random_vm_network.to_s).to eq("::8000:0:0:0/79")
    end

    it "returns nil if there is no ip6 address" do
      vm_host.net6 = nil
      expect(vm_host.ip6_random_vm_network).to be_nil
    end
  end

  describe "#ip6_reserved_network" do
    it "crashes if the prefix length for a VM is shorter than the host's prefix" do
      expect {
        vm_host.ip6_reserved_network(1)
      }.to raise_error RuntimeError, "BUG: host prefix must be is shorter than reserved prefix"
    end

    it "has no ipv6 reserved network when vendor used NDP" do
      vm_host.ip6 = nil
      expect(vm_host.ip6_reserved_network).to be_nil
    end
  end

  describe "#install_rhizome" do
    it "has a shortcut to install Rhizome" do
      st = vm_host.install_rhizome
      expect(st.prog).to eq("InstallRhizome")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "target_folder" => "host"])
    end
  end

  describe "#download_boot_image" do
    it "has a shortcut to download a new boot image" do
      st = vm_host.download_boot_image("my-image", custom_url: "https://example.com/my-image.raw", version: "20230303")
      expect(st.prog).to eq("DownloadBootImage")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "image_name" => "my-image", "custom_url" => "https://example.com/my-image.raw", "version" => "20230303", "download_r2" => true])
    end
  end

  describe "#move_to_location" do
    it "updates location and downloads boot images" do
      target_location = Location[Location::HETZNER_HEL1_ID]

      vm_host.move_to_location(target_location.id)

      expect(vm_host.reload.location_id).to eq target_location.id
      download_strands = Strand.where(prog: "DownloadBootImage").all
      downloaded_names = download_strands.map { it.stack.first["image_name"] }.sort
      expect(downloaded_names).to eq %w[almalinux-10 almalinux-9 debian-12 debian-13 github-ubuntu-2204 github-ubuntu-2404 postgres-ubuntu-2204 postgres-ubuntu-2604 ubuntu-jammy ubuntu-noble ubuntu-resolute].freeze
    end

    it "downloads github images when moving to github-runners location" do
      target_location = Location[Location::GITHUB_RUNNERS_ID]

      vm_host.move_to_location(target_location.id)

      expect(vm_host.reload.location_id).to eq target_location.id
      download_strands = Strand.where(prog: "DownloadBootImage").all
      downloaded_names = download_strands.map { it.stack.first["image_name"] }.sort
      expect(downloaded_names).to eq %w[github-ubuntu-2204 github-ubuntu-2404].freeze
    end

    it "logs and returns early if already in the target location" do
      expect(Clog).to receive(:emit).with("VmHost is already in this location")
      vm_host.move_to_location(vm_host.location_id)
      expect(Strand.where(prog: "DownloadBootImage").count).to eq 0
    end
  end

  describe "#download_firmware" do
    it "has a shortcut to download a new firmware for x64" do
      st = vm_host.download_firmware(version_x64: "202405", sha256_x64: "sha-1")
      expect(st.prog).to eq("DownloadFirmware")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "version" => "202405", "sha256" => "sha-1"])
    end

    it "has a shortcut to download a new firmware for arm64" do
      vm_host.arch = "arm64"
      st = vm_host.download_firmware(version_arm64: "202406", sha256_arm64: "sha-2")
      expect(st.prog).to eq("DownloadFirmware")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "version" => "202406", "sha256" => "sha-2"])
    end

    it "requires version and sha256 to download a new firmware" do
      vm_host.arch = "x64"
      expect { vm_host.download_firmware(sha256_x64: "thesha") }.to raise_error(ArgumentError, "No version provided")
      expect { vm_host.download_firmware(version_x64: "202405") }.to raise_error(ArgumentError, "No SHA-256 digest provided")
      vm_host.arch = "arm64"
      expect { vm_host.download_firmware(sha256_arm64: "thesha") }.to raise_error(ArgumentError, "No version provided")
      expect { vm_host.download_firmware(version_arm64: "202406") }.to raise_error(ArgumentError, "No SHA-256 digest provided")
    end
  end

  describe "#download_cloud_hypervisor" do
    it "has a shortcut to download a new version of cloud hypervisor for x64" do
      st = vm_host.download_cloud_hypervisor(version_x64: "35.1", sha256_ch_bin_x64: "sha-1", sha256_ch_remote_x64: "sha-2")
      expect(st.prog).to eq("DownloadCloudHypervisor")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "version" => "35.1", "sha256_ch_bin" => "sha-1", "sha256_ch_remote" => "sha-2"])
    end

    it "has a shortcut to download a new version of cloud hypervisor for arm64" do
      vm_host.arch = "arm64"
      st = vm_host.download_cloud_hypervisor(version_arm64: "35.1", sha256_ch_bin_arm64: "sha-3", sha256_ch_remote_arm64: "sha-4")
      expect(st.prog).to eq("DownloadCloudHypervisor")
      expect(st.stack).to eq(["subject_id" => vm_host.id, "version" => "35.1", "sha256_ch_bin" => "sha-3", "sha256_ch_remote" => "sha-4"])
    end

    it "requires version to download a new version of cloud hypervisor" do
      vm_host.arch = "x64"
      expect { vm_host.download_cloud_hypervisor(sha256_ch_bin_x64: "ch_sha", sha256_ch_remote_x64: "remote_sha") }.to raise_error(ArgumentError, "No version provided")
      vm_host.arch = "arm64"
      expect { vm_host.download_cloud_hypervisor(sha256_ch_bin_arm64: "ch_sha", sha256_ch_remote_arm64: "remote_sha") }.to raise_error(ArgumentError, "No version provided")
      vm_host.arch = "unexpectedarch"
      expect { vm_host.download_cloud_hypervisor(version_x64: "35.1", version_arm64: "35.1") }.to raise_error("BUG: unexpected architecture")
    end
  end

  describe "#ip4_random_vm_network" do
    it "returns nil if there is no available subnet" do
      ip4, address = vm_host.ip4_random_vm_network
      expect(ip4).to be_nil
      expect(address).to be_nil
    end

    it "returns an unused ip address if there is one" do
      address_id = Address.create(vm_host:, cidr: "128.0.0.0/30").tap(&:populate_ipv4_addresses).id
      ips = %w[128.0.0.0 128.0.0.1 128.0.0.2 128.0.0.3]

      4.times do
        ip4, r_address = vm_host.ip4_random_vm_network
        expect(r_address).to be_a Address
        expect(r_address.id).to eq address_id
        expect(ips).to include ip4.to_s

        project_id = Project.create(name: "test").id
        vm = Prog::Vm::Nexus.assemble("a a", project_id, force_host_id: vm_host.id)
        AssignedVmAddress.create(address_id:, dst_vm_id: vm.id, ip: ips.shift)
      end

      expect(Clog).not_to receive(:emit)
      expect(vm_host.ip4_random_vm_network).to eq [nil, nil]
    end
  end

  describe "#sshable_address" do
    it "returns the sshable address" do
      Address.create_with_id(vm_host.id, cidr: "128.0.0.1", routed_to_host_id: vm_host.id)
      AssignedHostAddress.create(ip: "128.0.0.1", address_id: vm_host.id, host_id: vm_host.id)
      expect(vm_host.sshable_address.ip.network.to_s).to eq("128.0.0.1")
    end
  end

  describe "#reimage" do
    it "fails for non development" do
      expect(Config).to receive(:development?).and_return(false)
      expect {
        vm_host.reimage
      }.to raise_error(RuntimeError, "BUG: reimage is only allowed in development")
    end

    it "reimages the server in development" do
      expect(Config).to receive(:development?).and_return(true)
      expect(provider_api).to receive(:reimage).with(no_args)
      vm_host.reimage
    end
  end

  describe "#hardware_reset" do
    it "hardware resets the server" do
      expect(provider_api).to receive(:hardware_reset).with(no_args)
      vm_host.hardware_reset
    end
  end

  describe "#leaseweb?" do
    def make_provider(name)
      HostProvider.create do
        it.id = vm_host.id
        it.server_identifier = "123"
        it.provider_name = name
      end
    end

    it "is false without a provider" do
      expect(vm_host.leaseweb?).to be false
    end

    it "is false for hetzner" do
      make_provider(HostProvider::HETZNER_PROVIDER_NAME)
      expect(vm_host.leaseweb?).to be false
    end

    it "is true for the base org" do
      make_provider(HostProvider::LEASEWEB_PROVIDER_NAME)
      expect(vm_host.leaseweb?).to be true
    end

    it "is true for the eu org" do
      make_provider(HostProvider::LEASEWEB_EU_PROVIDER_NAME)
      expect(vm_host.leaseweb?).to be true
    end
  end

  describe "#provider_api?" do
    def make_provider(name)
      HostProvider.create do
        it.id = vm_host.id
        it.server_identifier = "123"
        it.provider_name = name
      end
    end

    it "is false without a provider" do
      expect(vm_host.provider_api?).to be false
    end

    it "is false for a provider without an api" do
      make_provider("other")
      expect(vm_host.provider_api?).to be false
    end

    it "is true for hetzner" do
      make_provider(HostProvider::HETZNER_PROVIDER_NAME)
      expect(vm_host.provider_api?).to be true
    end

    it "is true for leaseweb" do
      make_provider(HostProvider::LEASEWEB_EU_PROVIDER_NAME)
      expect(vm_host.provider_api?).to be true
    end
  end

  describe "#power_on" do
    it "powers on the server" do
      expect(provider_api).to receive(:power_on).with(no_args)
      vm_host.power_on
    end
  end

  describe "#power_status" do
    it "returns the power status of the server" do
      expect(provider_api).to receive(:power_status).with(no_args).and_return("running")
      expect(vm_host.power_status).to eq "running"
    end
  end

  describe "#create_addresses" do
    let(:hetzner_ips) {
      [
        ["1.1.1.0/30", "1.1.1.1"],
        ["1.1.1.12/32", "1.1.0.0"],
        ["1.1.1.13/32", "1.1.1.1"],
        ["2a01:4f8:10a:128b::/64", "1.1.1.1"],
      ].map {
        Hosting::HetznerApis::IpInfo.new(ip_address: _1, source_host_ip: _2)
      }
    }

    # Server 91478's real /ips rows, with server 12493302's routed /26 bolted on
    # so one host exercises both of Leaseweb's shapes.
    def leaseweb_91478_ip_rows
      row = ->(ip, prefix_length, type: "NORMAL_IP", main_ip: false, gateway: "") {
        {"ip" => ip, "prefixLength" => prefix_length, "type" => type, "networkType" => "PUBLIC",
         "mainIp" => main_ip, "gateway" => gateway}
      }
      [
        row.call("23.105.171.112/26", 26, main_ip: true, gateway: "23.105.171.126"),
        row.call("23.105.176.0/29", 29, type: "NETWORK", gateway: "23.105.176.6"),
        row.call("23.105.176.1/29", 29, gateway: "23.105.176.6"),
        row.call("23.105.176.2/29", 29, gateway: "23.105.176.6"),
        row.call("23.105.176.3/29", 29, gateway: "23.105.176.6"),
        row.call("23.105.176.4/29", 29, type: "ROUTER1", gateway: "23.105.176.6"),
        row.call("23.105.176.5/29", 29, type: "ROUTER2", gateway: "23.105.176.6"),
        row.call("23.105.176.6/29", 29, type: "GATEWAY", gateway: "23.105.176.6"),
        row.call("23.105.176.7/29", 29, type: "BROADCAST", gateway: "23.105.176.6"),
        row.call("2607:f5b7:1:30:9::_112/64", 64, gateway: "2607:f5b7:1:30::1"),
        *(64..127).map { row.call("216.22.15.#{it}/26", 26) },
      ]
    end

    it "fails if the source host isn't in the database" do
      expect(provider_api).to receive(:pull_ips).with(no_args).and_return(hetzner_ips)
      expect { vm_host.create_addresses }.to raise_error(RuntimeError, "BUG: source host 1.1.1.1 isn't added to the database")
    end

    it "creates given addresses and doesn't make an api call when ips given" do
      vm_host.sshable.update(host: "1.1.0.0")
      Sshable.create(host: "1.1.1.1")

      expect { vm_host.create_addresses(ip_records: hetzner_ips) }.to change { vm_host.assigned_subnets_dataset.count }.by(4)
    end

    it "creates addresses" do
      expect(provider_api).to receive(:pull_ips).with(no_args).and_return(hetzner_ips)
      vm_host.sshable.update(host: "1.1.0.0")
      Sshable.create(host: "1.1.1.1")
      expect { vm_host.create_addresses }
        .to change { vm_host.assigned_subnets_dataset.count }.by(4)
        .and change { Strand.where(prog: "SetupNftables").count }.by(1)
    end

    it "does not setup nftables while preparing the vm host" do
      expect(provider_api).to receive(:pull_ips).with(no_args).and_return(hetzner_ips)
      vm_host.sshable.update(host: "1.1.0.0")
      Sshable.create(host: "1.1.1.1")
      vm_host.update(allocation_state: "unprepared")
      expect { vm_host.create_addresses }
        .to change { vm_host.assigned_subnets_dataset.count }.by(4)
        .and not_change { Strand.where(prog: "SetupNftables").count }
    end

    it "returns immediately if there are no addresses to create" do
      expect(provider_api).to receive(:pull_ips).with(no_args).and_return(nil)
      vm_host.create_addresses
      expect(vm_host.assigned_subnets_dataset.count).to eq(0)
    end

    it "skips already assigned subnets" do
      expect(provider_api).to receive(:pull_ips).with(no_args).and_return(hetzner_ips)
      vm_host.sshable.update(host: "1.1.0.0")
      Sshable.create(host: "1.1.1.1")
      Address.create(cidr: NetAddr::IPv4Net.parse("1.1.1.0/30"), routed_to_host_id: vm_host.id)
      expect { vm_host.create_addresses }.to change { vm_host.assigned_subnets_dataset.count }.by(3)
    end

    it "fails loudly when the provider hands an address another host still holds" do
      vm_host.sshable.update(host: "1.1.0.0")
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vm_host.id)

      vm_host2 = create_vm_host
      vm_host2.sshable.update(host: "1.1.1.1")
      ip_records = [Hosting::HetznerApis::IpInfo.new(ip_address: "1.1.1.0/30", source_host_ip: "1.1.1.1")]

      # Addresses never move between hosts, so a cidr collision is a bug to
      # surface, not a failover to re-point.
      expect { vm_host2.create_addresses(ip_records:) }.to raise_error Sequel::ValidationFailed, "cidr is already taken"
    end

    # The switched /29 members carry the segment's gateway. Its router ARPs for
    # them and the host answers by proxy, so VMs draw from them as from the
    # routed block Leaseweb sends to the main IP.
    it "opens the leaseweb switched segment to the vm pool alongside the routed block" do
      allow(Config).to receive_messages(
        leaseweb_connection_string: "https://api.leaseweb.com",
        leaseweb_api_key: "key123",
      )
      HostProvider.create do
        it.id = vm_host.id
        it.server_identifier = "91478"
        it.provider_name = HostProvider::LEASEWEB_PROVIDER_NAME
      end
      vm_host.sshable.update(host: "23.105.171.112")
      rows = leaseweb_91478_ip_rows
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/91478/ips").with(query: {limit: 50, offset: 0})
        .to_return(status: 200, body: JSON.generate(ips: rows.take(50), _metadata: {totalCount: rows.length}))
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/91478/ips").with(query: {limit: 50, offset: 50})
        .to_return(status: 200, body: JSON.generate(ips: rows.drop(50), _metadata: {totalCount: rows.length}))

      ip_records = vm_host.provider.api.pull_ips
      vm_host.create_addresses(ip_records:)
      netplan = Hosting::LeasewebNetplan.new(public_mac: "8c:84:74:54:ea:d0", internal_mac: nil, internal_ip: nil, ip_infos: ip_records,
        nameservers: ["23.19.53.53", "23.19.52.52"], search_domains: ["dedi.leaseweb.net"])

      expect(netplan.addresses_by_mac).to eq(
        "8c:84:74:54:ea:d0" => [
          "23.105.171.112/32",
          "216.22.15.64/26",
          "2607:f5b7:1:30:9::2/112",
        ],
      )
      # The gatewayed /112 never enters the registry: hosts and VMs strictly
      # never share a prefix, and nothing may present it as allocatable.
      expect(vm_host.assigned_subnets_dataset.select_order_map(:cidr).map(&:to_s)).to eq [
        "23.105.171.112/32",
        "23.105.176.1/32",
        "23.105.176.2/32",
        "23.105.176.3/32",
        "216.22.15.64/26",
      ]
      # The claim set is exactly the main IP; the segment members, the routed
      # block, and the delegated prefix belong to VMs, not the host.
      expect(vm_host.assigned_host_addresses_dataset.select_order_map(:ip).map(&:to_s)).to eq ["23.105.171.112/32"]
      # The VM pool and the nftables set SetupNftables drops traffic to until a
      # VM claims an address both take the segment members and the routed block.
      expect(DB[:ipv4_address].select_order_map(:ip).map(&:to_s)).to eq(["23.105.176.1", "23.105.176.2", "23.105.176.3"] + (65..126).map { "216.22.15.#{it}" })

      sn = Prog::SetupNftables.new(Strand.new(stack: [{"subject_id" => vm_host.id}], prog: "SetupNftables"))
      expect(sn.sshable).to receive(:_cmd).with("sudo host/bin/setup-nftables.rb \\[\\\"23.105.176.1/32\\\",\\\"23.105.176.2/32\\\",\\\"23.105.176.3/32\\\",\\\"216.22.15.64/26\\\"\\] \\[\\\"23.105.171.112\\\"\\]")
      expect { sn.start }.to exit({"msg" => "nftables was setup"})
    end
  end

  describe "#veth_pair_random_ip4_addr" do
    it "finds local ip to assign to veth* devices and eliminates already assigned" do
      vm_host
      vm = create_vm
      expect(SecureRandom).to receive(:random_number).with(32767 - 1024).and_return(5, 5)
      expect(vm_host.veth_pair_random_ip4_addr.network.to_s).to eq("169.254.0.10")
      vm.update(local_vetho_ip: "169.254.0.10", vm_host_id: vm_host.id)
      expect(vm_host.veth_pair_random_ip4_addr.network.to_s).to eq("169.254.0.12")
    end
  end

  describe "#page_on_sshable_failure?" do
    before { Strand.create_with_id(vm_host, prog: "Vm::HostNexus", label: "reboot") }

    it "returns false if the host is in the reboot label" do
      expect(vm_host.page_on_sshable_failure?).to be false
    end

    it "returns false if the host is in the unavailable label" do
      vm_host.strand.update(label: "unavailable")
      expect(vm_host.page_on_sshable_failure?).to be false
    end

    it "returns true if the host is in another label" do
      vm_host.strand.update(label: "hardware_reset")
      expect(vm_host.page_on_sshable_failure?).to be true
    end
  end

  describe "#init_health_monitor_session" do
    it "initiates a new health monitor session" do
      expect(vm_host.sshable).to receive(:start_fresh_session)
      vm_host.init_health_monitor_session
    end
  end

  describe "#init_metrics_export_session" do
    it "initiates a new health monitor session for metrics exporter" do
      expect(vm_host.sshable).to receive(:start_fresh_session)
      vm_host.init_metrics_export_session
    end
  end

  describe "#disk_device_ids" do
    it "returns disk device ids when StorageDevice has unix_device_list" do
      StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id1", "wwn-random-id2"])
      expect(vm_host.disk_device_ids).to eq(["wwn-random-id1", "wwn-random-id2"])
    end
  end

  describe "#disk_device_names" do
    it "returns disk device names" do
      StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id1", "wwn-random-id2"])
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("sda")
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id2").and_return("sdb")

      expect(vm_host.disk_device_names(ssh_session)).to eq(["sda", "sdb"])
    end
  end

  describe "#check_pulse" do
    let(:pulse) {
      {
        reading: "down",
        reading_rpt: 5,
        reading_chg: Time.now - 30,
      }
    }

    def dns_probe_cmd(nameserver)
      "timeout 5 ruby -rresolv -e 'd = Resolv::DNS.new(nameserver: [ARGV[0]]); d.timeouts = 2; d.getresource(\".\", Resolv::DNS::Resource::IN::SOA)' -- #{nameserver}"
    end

    def stub_dns_probe(nameserver, exitstatus)
      expect(ssh_session).to receive(:_exec!).with(dns_probe_cmd(nameserver)).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", exitstatus))
    end

    before do
      StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id1"])
      allow(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("sda")
      allow(ssh_session).to receive(:_exec!).with(dns_probe_cmd("8.8.8.8")).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      allow(ssh_session).to receive(:_exec!).with(dns_probe_cmd("2606:4700:4700::1111")).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      allow(ssh_session).to receive(:_exec!).with("cat /proc/sys/kernel/tainted").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("0\n", 0))
    end

    it "checks pulse" do
      Strand.create_with_id(vm_host, prog: "Prog::Vm::HostNexus", label: "wait")
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("true\n", 0))
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices": [{"name": "fd0","maj:min": "2:0","rm": true,"size": "4K","ro": false,"type": "disk","mountpoints": [null]},{"name": "sda","maj:min": "8:0","rm": false,"size": "2.2G","ro": false,"type": "disk","mountpoints": [null],"children": [{"name": "sda1","maj:min": "8:1","rm": false,"size": "2.1G","ro": false,"type": "part","mountpoints": ["/"]},{"name": "sda14","maj:min": "8:14","rm": false,"size": "4M","ro": false,"type": "part","mountpoints": [null]}]}]}', 0))
      file_path = "/test-file-monitor"
      expect(ssh_session).to receive(:_exec!).with("sudo bash -c head\\ -c\\ 1M\\ \\</dev/zero\\ \\>\\ #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect(ssh_session).to receive(:_exec!).with("sha256sum #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("30e14955ebf1352266dc2ff8067e68104607e750abb9d3b36582b8af909fcb58  #{file_path}\n", 0))
      expect(ssh_session).to receive(:_exec!).with("sudo rm #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect(ssh_session).to receive(:_exec!).with("sudo journalctl -kS -1min --no-pager").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("random ok logs", 0))
      expect(ssh_session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect(ssh_session).to receive(:_exec!).with("timeout 10 sudo systemctl show --property=SystemState --value").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("running\n", 0))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")

      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_raise Sshable::SshError
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
      expect(Semaphore.where(strand_id: vm_host.id, name: "checkup").count).to eq(1)
    end

    def stub_smartctl_sda_passes
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("true\n", 0))
    end

    def stub_empty_lsblk
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices":[]}', 0))
    end

    it "checks pulse on a non-default mountpoint with kernel errors" do
      stub_smartctl_sda_passes
      stub_empty_lsblk
      expect(ssh_session).to receive(:_exec!).with("sudo journalctl -kS -1min --no-pager").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("Nov 04 12:18:04 ubuntu kernel: Buffer I/O error on dev sda, logical block 1032, lost async page write", 0))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "checks pulse on a with read/write errors" do
      stub_smartctl_sda_passes
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices": [{"name": "fd0","maj:min": "2:0","rm": true,"size": "4K","ro": false,"type": "disk","mountpoints": [null]},{"name": "sda","maj:min": "8:0","rm": false,"size": "2.2G","ro": false,"type": "disk","mountpoints": [null],"children": [{"name": "sda1","maj:min": "8:1","rm": false,"size": "2.1G","ro": false,"type": "part","mountpoints": ["/"]},{"name": "sda14","maj:min": "8:14","rm": false,"size": "4M","ro": false,"type": "part","mountpoints": [null]}]}]}', 0))
      file_path = "/test-file-monitor"
      expect(ssh_session).to receive(:_exec!).with("sudo bash -c head\\ -c\\ 1M\\ \\</dev/zero\\ \\>\\ #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("failed to write file", 1))
      expect(ssh_session).to receive(:_exec!).with("sha256sum #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("30e14955ebf1352266dc2ff8067e68104607e750abb9d3b36582b8af909fcb58  #{file_path}\n", 0))
      expect(ssh_session).to receive(:_exec!).with("sudo rm #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("could not remove file", 1))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "checks pulse with kernel errors" do
      stub_smartctl_sda_passes
      stub_empty_lsblk
      expect(ssh_session).to receive(:_exec!).with("sudo journalctl -kS -1min --no-pager").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("exit code 1", 1))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "checks pulse with smartctl errors" do
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("false\n", 0))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "reports a missing storage device without running smartctl" do
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("/dev/disk/by-id/wwn-random-id1\n")
      expect(Clog).to receive(:emit).with("Storage device is missing", {storage_device_missing: {vm_host_ubid: vm_host.ubid, device_id: "wwn-random-id1"}}).and_call_original
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "runs smartctl without -d scsi on non-sd, non-nvme devices" do
      StorageDevice.create(vm_host_id: vm_host.id, name: "EXTRA", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id2"])
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id2").and_return("vda")
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("true\n", 0))
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/vda | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("false\n", 0))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    def stub_nvme_smart_log(critical_warning:, avail_spare: 100, spare_thresh: 10)
      payload = JSON.generate(
        critical_warning:,
        avail_spare:,
        spare_thresh:,
      )
      expect(ssh_session).to receive(:_exec!).with("sudo nvme smart-log -o json /dev/nvme0n1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(payload, 0))
    end

    def stub_remaining_health_checks_pass
      stub_empty_lsblk
      expect(ssh_session).to receive(:_exec!).with("sudo journalctl -kS -1min --no-pager").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect(ssh_session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc\n", 0))
      expect(ssh_session).to receive(:_exec!).with("timeout 10 sudo systemctl show --property=SystemState --value").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("running\n", 0))
    end

    it "checks pulse with nvme errors" do
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 1)
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "checks pulse with no nvme errors" do
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 0)
      stub_remaining_health_checks_pass
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
    end

    it "fails non-github-runner hosts on critical_warning 4" do
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 4)
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "fails when avail_spare is at or below spare_thresh even without a critical warning" do
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 0, avail_spare: 10, spare_thresh: 10)
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "passes github-runner hosts on critical_warning 4 when spare is above threshold" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 4, avail_spare: 99, spare_thresh: 10)
      stub_remaining_health_checks_pass
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
    end

    it "fails github-runner hosts on critical_warning 4 when spare is at or below threshold" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 4, avail_spare: 10, spare_thresh: 10)
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "fails github-runner hosts on critical_warning 1" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      expect(ssh_session).to receive(:_exec!).with("readlink -f /dev/disk/by-id/wwn-random-id1").and_return("nvme0n1")
      stub_nvme_smart_log(critical_warning: 1)
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    it "checks pulse on a non-default mountpoint with faulty read/write on disk" do
      stub_smartctl_sda_passes
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices": [{"name": "fd0","maj:min": "2:0","rm": true,"size": "4K","ro": false,"type": "disk","mountpoints": [null]},{"name": "sda","maj:min": "8:0","rm": false,"size": "2.2G","ro": false,"type": "disk","mountpoints": [null],"children": [{"name": "sda1","maj:min": "8:1","rm": false,"size": "2.1G","ro": false,"type": "part","mountpoints": ["/random-mountpoint"]},{"name": "sda14","maj:min": "8:14","rm": false,"size": "4M","ro": false,"type": "part","mountpoints": [null]}]}]}', 0))
      file_path = "/random-mountpoint/test-file-monitor"
      expect(ssh_session).to receive(:_exec!).with("sudo bash -c head\\ -c\\ 1M\\ \\</dev/zero\\ \\>\\ #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect(ssh_session).to receive(:_exec!).with("sha256sum #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("wrong-hash  /test-file\n", 0))
      expect(ssh_session).to receive(:_exec!).with("sudo rm #{file_path}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect(vm_host.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("down")
    end

    [IOError.new("closed stream"), Errno::ECONNRESET.new("recvfrom(2)")].each do |ex|
      it "reraises the exception for exception class: #{ex.class}" do
        expect(vm_host).to receive(:perform_health_checks).and_raise(ex)
        expect { vm_host.check_pulse(session:, previous_pulse: "notnil") }.to raise_error(ex)
      end
    end

    def stub_health_checks_pass
      stub_smartctl_sda_passes
      stub_remaining_health_checks_pass
    end

    it "reads dns egress up on both families and resolves an active page" do
      Prog::PageNexus.assemble("#{vm_host.ubid} IPv6 DNS egress failing", ["VmHostDnsEgressIpv6", vm_host.id], vm_host.ubid, resource_id: vm_host.id, severity: "warning")
      page = Page.from_tag_parts("VmHostDnsEgressIpv6", vm_host.id)
      stub_health_checks_pass
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:dns_egress4]).to eq("up")
      expect(pulse[:dns_egress4_rpt]).to eq(1)
      expect(pulse[:dns_egress6]).to eq("up")
      expect(pulse[:dns_egress6_rpt]).to eq(1)
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "does not page when dns egress is down for less than five probes" do
      stub_health_checks_pass
      stub_dns_probe("8.8.8.8", 1)
      previous = {dns_egress4: "down", dns_egress4_rpt: 3, dns_egress4_chg: Time.now - 600}
      pulse = vm_host.check_pulse(session:, previous_pulse: previous)
      expect(pulse[:dns_egress4]).to eq("down")
      expect(pulse[:dns_egress4_rpt]).to eq(4)
      expect(pulse[:dns_egress4_chg]).to eq(previous[:dns_egress4_chg])
      expect(Page.from_tag_parts("VmHostDnsEgressIpv4", vm_host.id)).to be_nil
    end

    it "does not page when dns egress is down for less than 300 seconds" do
      stub_health_checks_pass
      stub_dns_probe("8.8.8.8", 1)
      previous = {dns_egress4: "down", dns_egress4_rpt: 4, dns_egress4_chg: Time.now - 30}
      pulse = vm_host.check_pulse(session:, previous_pulse: previous)
      expect(pulse[:dns_egress4_rpt]).to eq(5)
      expect(Page.from_tag_parts("VmHostDnsEgressIpv4", vm_host.id)).to be_nil
    end

    it "pages once when dns egress stays down past both thresholds" do
      # The host reading is not under test: fail the health checks at
      # their first, cheapest command so both check_pulse calls need only
      # one stub, and drive the dns state through previous_pulse.
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("false\n", 0)).twice
      expect(ssh_session).to receive(:_exec!).with(dns_probe_cmd("8.8.8.8")).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0)).twice
      expect(ssh_session).to receive(:_exec!).with(dns_probe_cmd("2606:4700:4700::1111")).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 1)).twice
      previous = {dns_egress6: "down", dns_egress6_rpt: 4, dns_egress6_chg: Time.now - 300}
      pulse = vm_host.check_pulse(session:, previous_pulse: previous)
      expect(pulse[:dns_egress6_rpt]).to eq(5)
      page = Page.from_tag_parts("VmHostDnsEgressIpv6", vm_host.id)
      expect(page.severity).to eq("warning")
      expect(page.summary).to eq("#{vm_host.ubid} IPv6 DNS egress failing")
      expect(page.resource_id).to eq(vm_host.id)
      vm_host.check_pulse(session:, previous_pulse: pulse)
      expect(Page.count).to eq(1)
    end

    it "skips the IPv6 probe when the host has no IPv6" do
      vm_host.update(net6: nil)
      stub_health_checks_pass
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:dns_egress4]).to eq("up")
      expect(pulse).not_to have_key(:dns_egress6)
    end

    it "skips the IPv6 probe when IPv6 is disabled on the host" do
      vm_host.update(ipv6_disabled: true)
      stub_health_checks_pass
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:dns_egress4]).to eq("up")
      expect(pulse).not_to have_key(:dns_egress6)
    end

    it "treats a dns probe exception as down" do
      stub_health_checks_pass
      expect(ssh_session).to receive(:_exec!).with(dns_probe_cmd("8.8.8.8")).and_raise(Sshable::SshError.new("cmd", "", "", nil, nil))
      expect(Clog).to receive(:emit).with("DNS egress probe exception on VmHost #{vm_host.ubid}", instance_of(Hash)).and_call_original
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:dns_egress4]).to eq("down")
      expect(pulse[:dns_egress6]).to eq("up")
    end

    it "reraises connection errors from the dns probe" do
      stub_health_checks_pass
      expect(ssh_session).to receive(:_exec!).with(dns_probe_cmd("8.8.8.8")).and_raise(IOError.new("closed stream"))
      expect { vm_host.check_pulse(session:, previous_pulse: {}) }.to raise_error(IOError)
    end

    def stub_smartctl_sda_fails(times: 1)
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("false\n", 0)).exactly(times).times
    end

    def stub_kernel_taint(value, times: 1)
      expect(ssh_session).to receive(:_exec!).with("cat /proc/sys/kernel/tainted").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("#{value}\n", 0)).exactly(times).times
    end

    def assemble_kernel_taint_page
      Prog::PageNexus.assemble("#{vm_host.ubid} kernel tainted (oops): investigate", ["VmHostKernelTainted", vm_host.id], vm_host.ubid, resource_id: vm_host.id, severity: "warning")
      Page.from_tag_parts("VmHostKernelTainted", vm_host.id)
    end

    it "resolves an active kernel taint page when no paged flag is set" do
      page = assemble_kernel_taint_page
      stub_smartctl_sda_fails
      stub_kernel_taint(4096)
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:kernel_taint_flags]).to eq([])
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "pages with the names of the paged kernel taint flags" do
      stub_smartctl_sda_fails
      stub_kernel_taint(16 | 32 | 128 | 4096 | 16384)
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      expect(pulse[:kernel_taint_flags]).to eq(["machine check", "bad page", "oops", "soft lockup"])
      page = Page.from_tag_parts("VmHostKernelTainted", vm_host.id)
      expect(page.severity).to eq("warning")
      expect(page.summary).to eq("#{vm_host.ubid} kernel tainted (machine check, bad page, oops, soft lockup): investigate")
      expect(page.details["taint"]).to eq(20656)
      expect(page.resource_id).to eq(vm_host.id)
    end

    it "pages at warning for a bad page alone" do
      stub_smartctl_sda_fails
      stub_kernel_taint(32)
      vm_host.check_pulse(session:, previous_pulse: {})
      expect(Page.from_tag_parts("VmHostKernelTainted", vm_host.id).severity).to eq("warning")
    end

    it "keeps an operator's resolve of the kernel taint page while the paged flags stay the same" do
      page = assemble_kernel_taint_page
      page.incr_resolve
      stub_smartctl_sda_fails
      stub_kernel_taint(128 | 512)
      pulse = vm_host.check_pulse(session:, previous_pulse: {kernel_taint_flags: ["oops"]})
      expect(pulse[:kernel_taint_flags]).to eq(["oops"])
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "updates the kernel taint page when a paged flag is added" do
      page = assemble_kernel_taint_page
      stub_smartctl_sda_fails
      stub_kernel_taint(128 | 16384)
      vm_host.check_pulse(session:, previous_pulse: {kernel_taint_flags: ["oops"]})
      expect(page.reload.summary).to eq("#{vm_host.ubid} kernel tainted (oops, soft lockup): investigate")
      expect(page.severity).to eq("info")
    end

    it "escalates the kernel taint page to a warning when a hardware flag is added" do
      stub_smartctl_sda_fails(times: 2)
      stub_kernel_taint(128)
      pulse = vm_host.check_pulse(session:, previous_pulse: {})
      page = Page.from_tag_parts("VmHostKernelTainted", vm_host.id)
      expect(page.severity).to eq("info")

      stub_kernel_taint(128 | 16)
      vm_host.check_pulse(session:, previous_pulse: pulse)
      expect(page.reload.severity).to eq("warning")
      expect(page.summary).to eq("#{vm_host.ubid} kernel tainted (machine check, oops): investigate")
      expect(Semaphore.where(strand_id: page.id, name: "retrigger").count).to eq(1)
    end

    it "keeps the previous kernel taint flags when the taint cannot be read" do
      stub_health_checks_pass
      expect(ssh_session).to receive(:_exec!).with("cat /proc/sys/kernel/tainted").and_raise(Sshable::SshError.new("cmd", "", "", nil, nil))
      expect(Clog).to receive(:emit).with("Kernel taint read exception on VmHost #{vm_host.ubid}", instance_of(Hash)).and_call_original
      pulse = vm_host.check_pulse(session:, previous_pulse: {kernel_taint_flags: ["oops"]})
      expect(pulse[:kernel_taint_flags]).to eq(["oops"])
      expect(Page.count).to eq(0)
    end

    it "reraises connection errors from the kernel taint read" do
      stub_smartctl_sda_fails
      expect(ssh_session).to receive(:_exec!).with("cat /proc/sys/kernel/tainted").and_raise(IOError.new("closed stream"))
      expect { vm_host.check_pulse(session:, previous_pulse: {}) }.to raise_error(IOError)
    end
  end

  describe "#health_check_failure_reason" do
    before do
      expect(vm_host).to receive(:disk_device_names).with(ssh_session).and_return(["sda"])
      expect(vm_host).to receive(:storage_smart_failure_reason).with(ssh_session, ["sda"]).and_return(nil)
      expect(vm_host).to receive(:storage_read_write_failure_reason).with(ssh_session, ["sda"], test_file_suffix: "respirate").and_return(nil)
    end

    it "returns the failure of the first check that fails" do
      expect(vm_host).to receive(:storage_kernel_logs_failure_reason).with(ssh_session, ["sda"]).and_return("kernel logs are not readable")
      expect(vm_host).not_to receive(:clock_source_failure_reason)
      expect(vm_host.health_check_failure_reason(ssh_session, test_file_suffix: "respirate")).to eq("kernel logs are not readable")
    end

    it "returns nil if all checks pass" do
      expect(vm_host).to receive(:storage_kernel_logs_failure_reason).with(ssh_session, ["sda"]).and_return(nil)
      expect(vm_host).to receive(:clock_source_failure_reason).with(ssh_session).and_return(nil)
      expect(vm_host).to receive(:systemd_failure_reason).with(ssh_session).and_return(nil)
      expect(vm_host.health_check_failure_reason(ssh_session, test_file_suffix: "respirate")).to be_nil
    end
  end

  describe "#storage_smart_failure_reason" do
    def stub_nvme_smart_log(device_name, critical_warning)
      payload = JSON.generate(critical_warning:, avail_spare: 100, spare_thresh: 10)
      expect(ssh_session).to receive(:_exec!).with("sudo nvme smart-log -o json /dev/#{device_name}").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(payload, 0))
    end

    it "returns the failures of all devices" do
      expect(ssh_session).to receive(:_exec!).with("sudo smartctl -j -H /dev/sda -d scsi | jq .smart_status.passed").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("false\n", 0))
      stub_nvme_smart_log("nvme0n1", 0)
      stub_nvme_smart_log("nvme1n1", 4)
      expect(vm_host.storage_smart_failure_reason(ssh_session, ["sda", "nvme0n1", "nvme1n1", "disk/by-id/wwn-random-id1"])).to eq(
        "sda failed smartctl check, nvme1n1 failed nvme smart-log check (critical_warning: 4, avail_spare: 100, spare_thresh: 10), storage device wwn-random-id1 is missing",
      )
    end

    it "returns nil if all devices pass" do
      stub_nvme_smart_log("nvme0n1", 0)
      expect(vm_host.storage_smart_failure_reason(ssh_session, ["nvme0n1"])).to be_nil
    end
  end

  describe "#storage_read_write_failure_reason" do
    it "returns the mount point that fails" do
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices": [{"name": "sda","type": "disk","mountpoints": [null],"children": [{"name": "sda1","type": "part","mountpoints": ["/"]}]}]}', 0))
      expect(ssh_session).to receive(:_exec!).with("sudo bash -c head\\ -c\\ 1M\\ \\</dev/zero\\ \\>\\ /test-file-monitor").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("failed to write file", 1))
      expect(ssh_session).to receive(:_exec!).with("sha256sum /test-file-monitor").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 1))
      expect(ssh_session).to receive(:_exec!).with("sudo rm /test-file-monitor").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 1))
      expect(vm_host.storage_read_write_failure_reason(ssh_session, ["sda"], test_file_suffix: "monitor")).to eq("write/read/delete failed on mountpoint /")
    end

    it "returns nil if there is no mount point" do
      expect(ssh_session).to receive(:_exec!).with("lsblk --json").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new('{"blockdevices":[]}', 0))
      expect(vm_host.storage_read_write_failure_reason(ssh_session, ["sda"], test_file_suffix: "monitor")).to be_nil
    end
  end

  describe "#storage_kernel_logs_failure_reason" do
    def stub_kernel_logs(logs, exitstatus)
      expect(ssh_session).to receive(:_exec!).with("sudo journalctl -kS -1min --no-pager").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(logs, exitstatus))
    end

    it "returns the devices that have I/O errors" do
      stub_kernel_logs("kernel: Buffer I/O error on dev sda, logical block 1032\nkernel: Buffer I/O error on dev sdb, logical block 4\nkernel: Buffer I/O error on dev sda, logical block 1033", 0)
      expect(vm_host.storage_kernel_logs_failure_reason(ssh_session, ["sda", "sdb"])).to eq("buffer I/O errors on sda, sdb in kernel logs")
    end

    it "fails if the kernel logs are not readable" do
      stub_kernel_logs("exit code 1", 1)
      expect(vm_host.storage_kernel_logs_failure_reason(ssh_session, ["sda"])).to eq("kernel logs are not readable")
    end

    it "returns nil if there is no I/O error" do
      stub_kernel_logs("random ok logs", 0)
      expect(vm_host.storage_kernel_logs_failure_reason(ssh_session, ["sda"])).to be_nil
    end
  end

  describe "#clock_source_failure_reason" do
    it "succeeds if arm64 machine uses arch_sys_counter" do
      vm_host.arch = "arm64"
      expect(ssh_session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("arch_sys_counter", 0))
      expect(vm_host.clock_source_failure_reason(ssh_session)).to be_nil
    end

    it "succeeds if it uses tsc" do
      expect(ssh_session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect(vm_host.clock_source_failure_reason(ssh_session)).to be_nil
    end

    it "fails if it uses hpet" do
      expect(ssh_session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("hpet acpi_pm \n", 0))
      expect(Clog).to receive(:emit).with("unexpected clock source", Hash).and_call_original
      expect(vm_host.clock_source_failure_reason(ssh_session)).to eq("unexpected clock source: hpet acpi_pm")
    end
  end

  describe "#systemd_failure_reason" do
    it "succeeds if systemctl answers" do
      expect(ssh_session).to receive(:_exec!).with("timeout 10 sudo systemctl show --property=SystemState --value").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("running\n", 0))
      expect(vm_host.systemd_failure_reason(ssh_session)).to be_nil
    end

    it "fails if systemctl times out" do
      expect(ssh_session).to receive(:_exec!).with("timeout 10 sudo systemctl show --property=SystemState --value").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 124))
      expect(Clog).to receive(:emit).with("systemd does not respond", {systemd_not_responding: {vm_host_ubid: vm_host.ubid}}).and_call_original
      expect(vm_host.systemd_failure_reason(ssh_session)).to eq("systemd does not respond")
    end
  end

  describe "#io_cpu_count" do
    it "uses 2 cpus for AX161" do
      vm_host.total_cpus = 64
      expect(vm_host.io_cpu_count).to eq(2)
    end

    it "uses 4 cpus for RX220" do
      vm_host.total_cpus = 80
      expect(vm_host.io_cpu_count).to eq(4)
    end

    it "uses 4 cpus for AX162" do
      vm_host.total_cpus = 96
      expect(vm_host.io_cpu_count).to eq(4)
    end
  end

  describe "#allow_slices" do
    it "allows slices" do
      expect { vm_host.allow_slices }.to change(vm_host, :accepts_slices).to(true)
    end
  end

  describe "#disallow_slices" do
    it "disallows slices" do
      vm_host.accepts_slices = true
      expect { vm_host.disallow_slices }.to change(vm_host, :accepts_slices).to(false)
    end
  end

  describe "#provider_name" do
    it "returns the provider name" do
      HostProvider.create do |hp|
        hp.id = vm_host.id
        hp.server_identifier = "test-server-123"
        hp.provider_name = "hetzner"
      end
      expect(vm_host.provider_name).to eq("hetzner")
    end

    it "returns nil if there is no provider" do
      expect(vm_host.provider_name).to be_nil
    end
  end

  describe "#export_github_runner_metrics" do
    let(:vm) { create_vm(vm_host_id: vm_host.id, boot_image: "github-ubuntu-2404") }
    let(:runner) { GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", vm_id: vm.id, location_id: vm.location_id, installation_id: GithubInstallation.create(name: "inst", installation_id: 1, type: "User", project_id: vm.project_id).id) }
    let(:read_command) { "host/bin/runner-metrics-collect read #{vm.inhost_name}" }
    let(:ssh_options) { {session: ssh_session, timeout: 30, log: false} }

    before do
      allow(Config).to receive_messages(github_runner_metrics_project_id: Project.generate_uuid, victoria_metrics_endpoint_override: "http://victoria-metrics.test")
      runner.installation.project.set_ff_github_runner_metrics(true)
    end

    def expect_read(output, vm_name: vm.inhost_name)
      expect(vm_host.sshable).to receive(:_cmd).with("host/bin/runner-metrics-collect read #{vm_name}", **ssh_options).and_return(output)
    end

    def expect_ack(output = "", vm_name: vm.inhost_name)
      expect(vm_host.sshable).to receive(:_cmd).with("host/bin/runner-metrics-collect ack", stdin: "#{vm_name} 1.jsonl", **ssh_options).and_return(output)
    end

    def entry_line(vm_name = vm.inhost_name)
      entry = {"seq" => 1, "time" => Time.now.to_i}.merge(GithubRunnerMetrics::Entry::METRICS.to_h { |metric| [metric, 0] })
      "#{vm_name} 1.jsonl #{JSON.generate(entry)}\n"
    end

    def stub_import(status: 204)
      now = Time.at(Time.now.to_i)
      allow(Time).to receive(:now).and_return(now)
      allow(Config).to receive(:victoria_metrics_endpoint_override).and_return("http://victoria-metrics.test")
      stub_request(:post, "http://victoria-metrics.test/api/v1/import/prometheus?timestamp=#{now.to_i * 1000}").to_return(status:)
    end

    def expect_host_scrape
      expect(ssh_session).to receive(:_exec!).with("ls /home/rhizome/host/metrics/done | sort | head -n 4")
    end

    it "imports the samples of the host's runners of projects with runner metrics and acknowledges their files" do
      other_project_vm = create_vm(vm_host_id: vm_host.id)
      GithubRunner.create(label: "ubicloud-standard-2", repository_name: "other-repo", vm_id: other_project_vm.id, location_id: other_project_vm.location_id, installation_id: GithubInstallation.create(name: "other", installation_id: 2, type: "User", project_id: other_project_vm.project_id).id)
      other_host_vm = create_vm(vm_host_id: create_vm_host.id)
      GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", vm_id: other_host_vm.id, location_id: other_host_vm.location_id, installation_id: runner.installation_id)
      now = Time.at(Time.now.to_i)
      now_ms = now.to_i * 1000
      expect(Time).to receive(:now).and_return(now).at_least(:once)
      expect(Config).to receive(:victoria_metrics_endpoint_override).and_return("http://victoria-metrics.test").twice
      expect_read(entry_line)
      labels = "ubicloud_resource_id=\"#{runner.ubid}\",vm=\"#{vm.ubid}\",vm_host=\"#{vm_host.ubid}\""
      samples = GithubRunnerMetrics::Entry::METRICS.map { |metric| "#{metric}{#{labels}} 0 #{now_ms}\n" }.join
      import = stub_request(:post, "http://victoria-metrics.test/api/v1/import/prometheus?timestamp=#{now_ms}")
        .with { Zlib.gunzip(it.body) == samples }
        .to_return(status: 204)
      expect_ack

      vm_host.export_github_runner_metrics(session)
      expect(import).to have_been_requested
    end

    it "reads nothing when there is no VictoriaMetrics to import the samples into" do
      allow(Config).to receive(:victoria_metrics_endpoint_override).and_return(nil)

      expect(vm_host.export_github_runner_metrics(session)).to be_nil
    end

    it "does nothing when there are no files" do
      expect_read("")

      vm_host.export_github_runner_metrics(session)
    end

    it "pages for a VM with invalid output, stops reading it, and resolves the page once it is gone and there are valid samples" do
      expect_read("#{vm.inhost_name} 1.jsonl []\n")
      expect(Clog).to receive(:emit).with("Invalid GitHub runner metrics", {invalid_github_runner_metrics: {ubid: vm_host.ubid, errors: {vm.inhost_name => "entry does not have the expected keys"}}}).and_call_original
      vm_host.export_github_runner_metrics(session)
      page = Page.from_tag_parts("GithubRunnerMetricsInvalid", vm_host.id)
      expect(page.summary).to eq("Invalid GitHub runner metrics on #{vm_host.ubid}")

      other_vm = create_vm(vm_host_id: vm_host.id)
      GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", vm_id: other_vm.id, location_id: other_vm.location_id, installation_id: runner.installation_id)
      expect_read(entry_line(other_vm.inhost_name), vm_name: other_vm.inhost_name)
      expect_ack(vm_name: other_vm.inhost_name)
      stub_import
      vm_host.export_github_runner_metrics(session)
      expect(page.semaphores_dataset.map(:name)).to eq []

      vm.update(vm_host_id: create_vm_host.id)
      expect_read(entry_line(other_vm.inhost_name), vm_name: other_vm.inhost_name)
      expect_ack(vm_name: other_vm.inhost_name)
      vm_host.export_github_runner_metrics(session)
      expect(page.semaphores_dataset.map(:name)).to eq ["resolve"]
    end

    it "does not read a host whose VMs all had invalid output" do
      expect_read("#{vm.inhost_name} invalid unexpected file name\n")
      vm_host.export_github_runner_metrics(session)

      expect(vm_host.export_github_runner_metrics(session)).to be_nil
    end

    it "pages for a VM whose agent keeps a file from deletion" do
      stub_import
      expect_read(entry_line)
      expect_ack("#{vm.inhost_name} invalid 1.jsonl can't be deleted: Errno::EPERM\n")
      expect(Clog).to receive(:emit).with("Invalid GitHub runner metrics", {invalid_github_runner_metrics: {ubid: vm_host.ubid, errors: {vm.inhost_name => "1.jsonl can't be deleted: Errno::EPERM"}}}).and_call_original

      vm_host.export_github_runner_metrics(session)
      expect(Page.from_tag_parts("GithubRunnerMetricsInvalid", vm_host.id).summary).to eq("Invalid GitHub runner metrics on #{vm_host.ubid}")
    end

    it "pages for a VM with invalid output, and still imports the samples of others" do
      other_vm = create_vm(vm_host_id: vm_host.id)
      GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", vm_id: other_vm.id, location_id: other_vm.location_id, installation_id: runner.installation_id)
      read_both = satisfy { it.split(" ").sort == ["host/bin/runner-metrics-collect", "read", vm.inhost_name, other_vm.inhost_name].sort }
      expect(vm_host.sshable).to receive(:_cmd).with(read_both, **ssh_options).and_return("#{other_vm.inhost_name} 1.jsonl []\n#{entry_line}")
      import = stub_import
      expect_ack

      vm_host.export_github_runner_metrics(session)
      expect(Page.from_tag_parts("GithubRunnerMetricsInvalid", vm_host.id).summary).to eq("Invalid GitHub runner metrics on #{vm_host.ubid}")
      expect(import).to have_been_requested
    end

    it "looks for a page from before monitor started once, even across sessions" do
      page = Prog::PageNexus.assemble("Invalid GitHub runner metrics on #{vm_host.ubid}", vm_host.github_runner_metrics_page_tag, vm_host.ubid, resource_id: vm_host.id).subject
      stub_import
      expect_read(entry_line)
      expect_ack
      vm_host.export_github_runner_metrics(session)
      page.decr_resolve

      new_session = {ssh_session:}
      expect_read(entry_line)
      expect_ack
      vm_host.export_github_runner_metrics(new_session)
      expect(page.semaphores_dataset.map(:name)).to eq []
    end

    def export_without_agent(times, output: "#{vm.inhost_name}\n")
      times.times do
        expect_read(output)
        vm_host.export_github_runner_metrics({ssh_session:})
      end
    end

    it "logs once that a ready runner's agent has not been running for 12 exports, even across sessions" do
      runner.update(ready_at: Time.now)
      labels = {"ubicloud_resource_id" => runner.ubid, "vm" => vm.ubid, "vm_host" => vm_host.ubid}
      expect(Clog).to receive(:emit).with("GitHub runner metrics agent is not running", {github_runner_metrics_missing: labels}).and_call_original

      export_without_agent(13)
    end

    it "counts the exports without a running agent again after it was running" do
      runner.update(ready_at: Time.now)
      expect(Clog).not_to receive(:emit).with("GitHub runner metrics agent is not running", anything)

      export_without_agent(11)
      export_without_agent(1, output: "")
      export_without_agent(11)
    end

    it "does not expect a running agent before the runner is ready" do
      expect(Clog).not_to receive(:emit).with("GitHub runner metrics agent is not running", anything)

      export_without_agent(12)
    end

    it "does nothing when no runner's project enables runner metrics" do
      runner.installation.project.set_ff_github_runner_metrics(false)

      expect(vm_host.export_github_runner_metrics(session)).to be_nil
    end

    it "does nothing when no project is configured" do
      expect(Config).to receive(:github_runner_metrics_project_id).and_return(nil)

      expect(vm_host.export_github_runner_metrics(session)).to be_nil
    end

    it "collects runner metrics after exporting the host's metrics" do
      expect_host_scrape.ordered.and_return("")
      expect_read("").ordered

      expect(vm_host.export_metrics(session:, tsdb_client: nil)).to be_nil
    end

    it "logs a runner metrics failure without failing the host's export, and looks up the client again" do
      stub_import(status: 500)
      # Each lookup of the client asks for the override twice.
      expect(Config).to receive(:victoria_metrics_endpoint_override).and_return("http://victoria-metrics.test").exactly(4).times
      expect(Clog).to receive(:emit).with("GitHub runner metrics export has failed.", {github_runner_metrics_export_failure: hash_including(ubid: vm_host.ubid, exception: hash_including(class: "VictoriaMetrics::ClientError"))}).and_call_original.twice

      2.times do
        expect_host_scrape.and_return("")
        expect_read(entry_line)
        expect(vm_host.export_metrics(session:, tsdb_client: nil)).to be_nil
      end
    end

    it "fails for a broken connection before collecting runner metrics, to reconnect" do
      expect_host_scrape.and_raise(IOError, "closed stream")

      expect { vm_host.export_metrics(session:, tsdb_client: nil) }.to raise_error(IOError, "closed stream")
    end

    {
      "the host does not answer" => Sshable::SshTimeout.new("read", "", "", nil, nil),
      "the connection breaks" => IOError.new("closed stream"),
    }.each do |problem, error|
      it "fails when #{problem} while collecting runner metrics, to reconnect" do
        expect_host_scrape.and_return("")
        expect(vm_host.sshable).to receive(:_cmd).with(read_command, **ssh_options).and_raise(error)

        expect { vm_host.export_metrics(session:, tsdb_client: nil) }.to raise_error(error)
      end
    end
  end

  describe "#metrics_config" do
    it "returns the right metrics config" do
      expect(Config).to receive(:monitoring_service_project_id).and_return("d272dc1f-52ba-4e52-9bcc-f90dce42a226")
      expect(vm_host.metrics_config).to eq({
        endpoints: [
          "http://localhost:9100/metrics",
        ],
        max_file_retention: 120,
        interval: "30s",
        additional_labels: {ubicloud_resource_id: vm_host.ubid, location_name: "hetzner-fsn1", location_display_name: "eu-central-h1"},
        exclude_metrics: [
          "[{,]device=\"vetho",
          "^(# (HELP|TYPE) )?(node_cpu_frequency_|node_cpu_scaling_(frequency_(min|max)_hertz|governor)|node_schedstat_|node_cooling_device_|node_scrape_collector_)",
        ],
        metrics_dir: "/home/rhizome/host/metrics",
        project_id: "d272dc1f-52ba-4e52-9bcc-f90dce42a226",
      })
    end

    it "adds the data center label when the host has one" do
      vm_host.update(data_center: "FSN1-DC16")

      expect(vm_host.metrics_config[:additional_labels]).to eq({
        ubicloud_resource_id: vm_host.ubid,
        location_name: "hetzner-fsn1",
        location_display_name: "eu-central-h1",
        data_center: "FSN1-DC16",
      })
    end
  end

  describe ".packet_loss_probe_assignments" do
    def create_hosts(data_centers, location_id: Location::HETZNER_FSN1_ID, provider_name: nil)
      data_centers.map do |data_center|
        host = create_vm_host(location_id:, data_center:)
        if provider_name
          HostProvider.create do
            it.id = host.id
            it.server_identifier = host.ubid
            it.provider_name = provider_name
          end
        end
        host
      end
    end

    def expected_peers(host, hosts, same:, outside:)
      mates = hosts.select { it.data_center == host.data_center }.sort_by(&:id)
      hashed = hosts.sort_by { Digest::SHA256.digest(it.id) }
      others = hashed.rotate(hashed.index(host) + 1).reject { it.data_center == host.data_center }
      (mates.rotate(mates.index(host) + 1).first(same) + others.first(outside)).map(&:id)
    end

    it "assigns a single host no peers" do
      host = create_vm_host(data_center: "dc1")

      expect(described_class.packet_loss_probe_assignments).to eq({host.id => []})
    end

    it "assigns three same data center peers by id, then two outside peers by hash" do
      hosts = create_hosts(%w[dc1 dc1 dc1 dc1 dc1 dc2 dc2 dc2])
      dc1, dc2 = hosts.partition { it.data_center == "dc1" }
      expected = dc1.to_h { [it.id, expected_peers(it, hosts, same: 3, outside: 2)] }
        .merge(dc2.to_h { [it.id, expected_peers(it, hosts, same: 2, outside: 3)] })

      expect(described_class.packet_loss_probe_assignments).to eq(expected)
    end

    it "takes the missing same data center peers from other data centers" do
      hosts = create_hosts(%w[dc1 dc1 dc2 dc2 dc2 dc2 dc2 dc2])
      dc1, dc2 = hosts.partition { it.data_center == "dc1" }
      expected = dc1.to_h { [it.id, expected_peers(it, hosts, same: 1, outside: 4)] }
        .merge(dc2.to_h { [it.id, expected_peers(it, hosts, same: 3, outside: 2)] })
      result = described_class.packet_loss_probe_assignments

      expect(result).to eq(expected)
      dc2.each { expect(result[it.id].last(2)).to match_array(dc1.map(&:id)) }
    end

    it "gives a host alone in its data center five outside peers" do
      hosts = create_hosts(%w[dc1 dc2 dc3 dc4 dc5 dc6])
      result = described_class.packet_loss_probe_assignments

      hosts.each { expect(result[it.id]).to eq(expected_peers(it, hosts, same: 0, outside: 5)) }
      hosts.each { expect(result[it.id]).to match_array(hosts.map(&:id) - [it.id]) }
    end

    it "takes more same data center peers when one outside host exists" do
      dc1 = create_hosts(%w[dc1 dc1 dc1 dc1 dc1 dc1])
      lone, = create_hosts(%w[dc2])
      hosts = dc1 + [lone]
      result = described_class.packet_loss_probe_assignments

      dc1.each { expect(result[it.id]).to eq(expected_peers(it, hosts, same: 4, outside: 1)) }
      dc1.each { expect(result[it.id].last).to eq(lone.id) }
      expect(result[lone.id]).to eq(expected_peers(lone, hosts, same: 0, outside: 5))
    end

    it "assigns the next five hosts by id in a location with one data center" do
      hosts = create_hosts(%w[dc1 dc1 dc1 dc1 dc1 dc1 dc1])
      sorted = hosts.sort_by(&:id)

      expect(described_class.packet_loss_probe_assignments).to eq(sorted.each_with_index.to_h { |host, index| [host.id, Array.new(5) { |offset| sorted[(index + offset + 1) % 7].id }] })
    end

    it "treats hosts without a data center as one data center" do
      hosts = create_hosts([nil, nil, nil, nil, "dc1", "dc1"])
      unnamed, dc1 = hosts.partition { it.data_center.nil? }
      expected = unnamed.to_h { [it.id, expected_peers(it, hosts, same: 3, outside: 2)] }
        .merge(dc1.to_h { [it.id, expected_peers(it, hosts, same: 1, outside: 4)] })

      expect(described_class.packet_loss_probe_assignments).to eq(expected)
    end

    it "leaves an unprepared host out of the keys and the peers" do
      h1, h2 = create_hosts(%w[dc1 dc2])
      create_vm_host(data_center: "dc1", allocation_state: "unprepared")

      expect(described_class.packet_loss_probe_assignments).to eq({h1.id => [h2.id], h2.id => [h1.id]})
    end

    it "keeps the peers of each location apart" do
      f1, f2 = create_hosts(%w[dc1 dc2])
      h1, h2 = create_hosts(%w[dc1 dc2], location_id: Location::HETZNER_HEL1_ID)

      expect(described_class.packet_loss_probe_assignments).to eq({
        f1.id => [f2.id],
        f2.id => [f1.id],
        h1.id => [h2.id],
        h2.id => [h1.id],
      })
    end

    it "changes only the lists that contained a removed host" do
      hosts = create_hosts(%w[dc1 dc1 dc1 dc1 dc1 dc1 dc2 dc2 dc2 dc2 dc2 dc2])
      before = described_class.packet_loss_probe_assignments
      removed = hosts.first
      removed.update(allocation_state: "unprepared")
      after = described_class.packet_loss_probe_assignments

      expect(after.key?(removed.id)).to be false
      expect(after.reject { |id, peers| peers == before[id] }.keys).to match_array(before.select { |_, peers| peers.include?(removed.id) }.keys)
    end

    it "keeps providers apart when they use the same data center name" do
      h1, h2 = create_hosts(%w[dc1 dc1], provider_name: HostProvider::HETZNER_PROVIDER_NAME)
      l1, l2 = create_hosts(%w[dc1 dc1], provider_name: HostProvider::LEASEWEB_PROVIDER_NAME)

      expect(described_class.packet_loss_probe_assignments).to eq({
        h1.id => [h2.id],
        h2.id => [h1.id],
        l1.id => [l2.id],
        l2.id => [l1.id],
      })
    end

    it "groups hosts without a provider apart from hosts with one" do
      n1, n2 = create_hosts(%w[dc1 dc2])
      h1, h2 = create_hosts(%w[dc1 dc2], provider_name: HostProvider::HETZNER_PROVIDER_NAME)

      expect(described_class.packet_loss_probe_assignments).to eq({
        n1.id => [n2.id],
        n2.id => [n1.id],
        h1.id => [h2.id],
        h2.id => [h1.id],
      })
    end

    it "treats leaseweb and leaseweb-eu as one provider" do
      a, = create_hosts(%w[r1], provider_name: HostProvider::LEASEWEB_PROVIDER_NAME)
      b, = create_hosts(%w[r2], provider_name: HostProvider::LEASEWEB_EU_PROVIDER_NAME)

      expect(described_class.packet_loss_probe_assignments).to eq({a.id => [b.id], b.id => [a.id]})
    end

    it "assigns no peers to the only host of its provider in a location" do
      h1, h2 = create_hosts(%w[dc1 dc2], provider_name: HostProvider::HETZNER_PROVIDER_NAME)
      lone, = create_hosts(%w[r1], provider_name: HostProvider::LEASEWEB_PROVIDER_NAME)

      expect(described_class.packet_loss_probe_assignments).to eq({h1.id => [h2.id], h2.id => [h1.id], lone.id => []})
    end
  end
end

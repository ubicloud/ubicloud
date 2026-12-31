# frozen_string_literal: true

require "open3"
require "tmpdir"
require_relative "../../model/spec_helper"

RSpec.describe Prog::Vm::HostNexus do
  subject(:nx) { described_class.new(st) }

  let(:st) { described_class.assemble("192.168.0.1") }
  let(:vm_host) { nx.vm_host }
  let(:sshable) { nx.sshable }

  before do
    allow(sshable).to receive(:start_fresh_session).and_return(Net::SSH::Connection::Session.allocate)
  end

  describe ".set_custom_kernel_version" do
    it "sets the version in the frame of the host nexus" do
      frame = st.stack.first
      st.update(stack: [{"subject_id" => st.id}, frame])

      described_class.set_custom_kernel_version([st.id], "6.8.0-1.1+ubi1")
      expect(st.reload.stack).to eq([{"subject_id" => st.id}, frame.merge("custom_kernel_version" => "6.8.0-1.1+ubi1")])
      expect(described_class.custom_kernel_version(st.id)).to eq("6.8.0-1.1+ubi1")

      described_class.set_custom_kernel_version(st.id, false)
      expect(described_class.custom_kernel_version(st.id)).to be(false)
    end
  end

  describe ".custom_kernel_strands" do
    it "returns the host nexus strands with the version" do
      other = described_class.assemble("192.168.0.2")
      described_class.set_custom_kernel_version([st.id, other.id], "6.8.0-1.1+ubi1")
      described_class.set_custom_kernel_version(other.id, "6.8.0-2.2+ubi1")
      described_class.assemble("192.168.0.3")

      expect(described_class.custom_kernel_strands("6.8.0-1.1+ubi1").select_map(:id)).to eq([st.id])
    end
  end

  describe ".assemble" do
    it "fails if location doesn't exist" do
      expect {
        described_class.assemble("127.0.0.1", location_id: nil)
      }.to raise_error RuntimeError, "No existing Location"
    end

    it "creates addresses properly for a regular host" do
      st = described_class.assemble("127.0.0.1")
      expect(st).to be_a Strand
      expect(st.label).to eq("start")
      expect(st.subject.assigned_subnets.count).to eq(1)
      expect(st.subject.assigned_subnets.first.cidr.to_s).to eq("127.0.0.1/32")

      expect(st.subject.assigned_host_addresses.count).to eq(1)
      expect(st.subject.assigned_host_addresses.first.ip.to_s).to eq("127.0.0.1/32")
      expect(st.subject.provider).to be_nil
    end

    it "creates the given ipv4 subnets and populates their addresses" do
      st = described_class.assemble("127.0.0.1", ipv4_subnets: ["89.117.242.160/28", "89.117.243.8/30"])
      expect(st.subject.assigned_subnets.map { it.cidr.to_s }).to contain_exactly("127.0.0.1/32", "89.117.242.160/28", "89.117.243.8/30")
      expect(st.subject.assigned_host_addresses.map { it.ip.to_s }).to eq(["127.0.0.1/32"])
      expect(DB[:ipv4_address].select_order_map(:ip).map(&:to_s)).to eq((160..175).map { "89.117.242.#{it}" } + (8..11).map { "89.117.243.#{it}" })
    end

    it "keeps the host ip, network and broadcast address out of the pool of a subnet holding the host ip" do
      st = described_class.assemble("146.94.217.2", ipv4_subnets: ["146.94.217.2/28"])
      expect(st.subject.assigned_subnets.map { it.cidr.to_s }).to contain_exactly("146.94.217.2/32", "146.94.217.0/28")
      expect(DB[:ipv4_address].select_order_map(:ip).map(&:to_s)).to eq(["146.94.217.1"] + (3..14).map { "146.94.217.#{it}" })
    end

    it "creates the provider and the host address for a provider without an api" do
      st = described_class.assemble("127.0.0.1", provider_name: "other", server_identifier: "1")
      expect(st.subject.provider_name).to eq("other")
      expect(st.subject.provider.server_identifier).to eq("1")
      expect(st.subject.assigned_subnets.map { it.cidr.to_s }).to eq(["127.0.0.1/32"])
      expect(st.subject.assigned_host_addresses.map { it.ip.to_s }).to eq(["127.0.0.1/32"])
    end

    it "sets the server name and leaves the other provider api pulls to the strand for a hetzner host" do
      rename = stub_request(:post, "https://robot-ws.your-server.de/server/1").to_return(status: 200, body: "{}")
      st = described_class.assemble("127.0.0.1", provider_name: HostProvider::HETZNER_PROVIDER_NAME, server_identifier: "1")
      expect(rename.with(body: {server_name: st.subject.ubid})).to have_been_requested.once
      expect(st.label).to eq("start")
      expect(st.subject.provider_name).to eq(HostProvider::HETZNER_PROVIDER_NAME)
      expect(st.subject.assigned_subnets).to eq []
      expect(st.subject.data_center).to be_nil
      expect(st.subject.inventory).to be_nil
    end

    it "fails for a server identifier the provider does not know" do
      stub_request(:post, "https://robot-ws.your-server.de/server/1").to_return(status: 404, body: "{}")
      expect {
        described_class.assemble("127.0.0.1", provider_name: HostProvider::HETZNER_PROVIDER_NAME, server_identifier: "1")
      }.to raise_error(Excon::Error::NotFound)
    end

    it "does not set the server name in development" do
      expect(Config).to receive(:development?).and_return(true)
      st = described_class.assemble("127.0.0.1", provider_name: HostProvider::HETZNER_PROVIDER_NAME, server_identifier: "1")
      expect(st.label).to eq("start")
    end

    it "stores vhost_block_backend settings in stack" do
      st = described_class.assemble("127.0.0.1", vhost_block_backend_version: "v0.2.2")
      expect(st.stack.first["vhost_block_backend_version"]).to eq("v0.2.2")

      st = described_class.assemble("1.2.3.4")
      expect(st.stack.first["vhost_block_backend_version"]).to eq(Config.vhost_block_backend_version)
    end

    it "stores install_os in stack" do
      st = described_class.assemble("127.0.0.1")
      expect(st.stack.first["install_os"]).to be false

      st = described_class.assemble("1.2.3.4", install_os: true)
      expect(st.stack.first["install_os"]).to be true

      st = described_class.assemble("1.2.3.5", install_os: "Debian-1300-trixie-amd64-base.tar.gz")
      expect(st.stack.first["install_os"]).to eq "Debian-1300-trixie-amd64-base.tar.gz"
    end

    it "stores ipv6_disabled on the host" do
      expect(described_class.assemble("127.0.0.1").subject.ipv6_disabled).to be false
      expect(described_class.assemble("1.2.3.4", ipv6_disabled: true).subject.ipv6_disabled).to be true
    end
  end

  def assemble_hetzner_host(**)
    stub_request(:post, "https://robot-ws.your-server.de/server/1").to_return(status: 200, body: "{}")
    described_class.assemble("127.0.0.1", provider_name: HostProvider::HETZNER_PROVIDER_NAME, server_identifier: "1", **)
  end

  def stub_hetzner_server(dc: "fsn1-dc14")
    stub_request(:get, "https://robot-ws.your-server.de/server/1").to_return(status: 200, body: JSON.generate(server: {dc:, product: "AX102"}))
  end

  describe "#create_addresses" do
    let(:st) { assemble_hetzner_host }

    before do
      stub_request(:get, "https://robot-ws.your-server.de/ip").to_return(status: 200, body: JSON.generate([{ip: {ip: "127.0.0.1", server_ip: "127.0.0.1"}}]))
      stub_request(:get, "https://robot-ws.your-server.de/subnet").to_return(status: 200, body: JSON.generate([
        {subnet: {ip: "30.30.30.32", mask: 29, server_ip: "127.0.0.1"}},
        {subnet: {ip: "2a01:4f8:10a:128b::", mask: 64, server_ip: "127.0.0.1"}},
      ]))
      stub_request(:get, "https://robot-ws.your-server.de/failover").to_return(status: 404)
    end

    it "creates the addresses from the provider api, sets a deadline, and hops to pull_server_info" do
      expect { nx.create_addresses }.to hop("pull_server_info")
      expect(vm_host.assigned_subnets_dataset.select_map(:cidr).map(&:to_s).sort).to eq ["127.0.0.1/32", "2a01:4f8:10a:128b::/64", "30.30.30.32/29"]
      expect(vm_host.assigned_host_addresses_dataset.select_map(:ip).map(&:to_s)).to eq ["127.0.0.1/32"]
      expect(nx.strand.stack.first["deadline_target"]).to eq("setup_ssh_keys")
    end

    it "does not create the addresses again when run again" do
      counts = -> { [Address.count, AssignedHostAddress.count, DB[:ipv4_address].count] }
      expect { nx.create_addresses }.to hop("pull_server_info")
      expect(counts.call).to eq [3, 1, 8]
      expect { described_class.new(Strand[st.id]).create_addresses }.to hop("pull_server_info")
      expect(counts.call).to eq [3, 1, 8]
    end
  end

  describe "#pull_server_info" do
    let(:st) { assemble_hetzner_host }

    it "sets the data center, creates the inventory, and hops to setup_ssh_keys" do
      stub_hetzner_server
      expect { nx.pull_server_info }.to hop("setup_ssh_keys")
      expect(vm_host.reload.data_center).to eq "fsn1-dc14"
      expect(vm_host.inventory.server_model).to eq "AX102"
    end

    it "updates the data center and keeps the existing inventory when run again" do
      VmHostInventory.create(server_model: "AX102", monthly_price: 100, currency: "EUR") { it.id = vm_host.id }
      stub_hetzner_server(dc: "fsn1-dc15")
      expect { nx.pull_server_info }.to hop("setup_ssh_keys")
      expect(vm_host.reload.data_center).to eq "fsn1-dc15"
      expect(vm_host.inventory).to have_attributes(server_model: "AX102", monthly_price: 100, currency: "EUR")
    end

    context "when installing the OS" do
      let(:st) { assemble_hetzner_host(install_os: true) }

      it "hops to install_host_os" do
        stub_hetzner_server
        expect { nx.pull_server_info }.to hop("install_host_os")
      end
    end
  end

  describe "leaseweb provider labels" do
    def run_provider_labels(st)
      nx = described_class.new(st)
      expect { nx.start }.to hop("create_addresses")
      expect { nx.create_addresses }.to hop("pull_server_info")
      expect { nx.pull_server_info }.to hop("setup_ssh_keys")
      st.subject.reload
    end

    it "creates addresses and inventory from the leaseweb api" do
      allow(Config).to receive_messages(
        leaseweb_connection_string: "https://api.leaseweb.com",
        leaseweb_api_key: "key123",
      )
      rows = [
        {ip: "216.22.50.197/26", prefixLength: 26, type: "NORMAL_IP", networkType: "PUBLIC", mainIp: true, gateway: "216.22.50.254"},
        {ip: "216.22.15.64/26", prefixLength: 26, type: "NORMAL_IP", networkType: "PUBLIC", mainIp: false, gateway: ""},
        {ip: "216.22.15.65/26", prefixLength: 26, type: "NORMAL_IP", networkType: "PUBLIC", mainIp: false, gateway: ""},
        {ip: "2607:f5b7:3:104::_64/64", prefixLength: 64, type: "NORMAL_IP", networkType: "PUBLIC", mainIp: false, gateway: ""},
      ]
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/123/ips").with(query: {limit: 50, offset: 0})
        .to_return(status: 200, body: JSON.generate(ips: rows, _metadata: {totalCount: rows.length}))
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/123")
        .to_return(status: 200, body: JSON.generate(
          location: {site: "AMS-01", suite: "8", rack: "9200"},
          rack: {capacity: "10G"},
          specs: {
            chassis: "HPE RL300",
            cpu: {type: "Ampere Altra Max M128-30", quantity: 2},
            ram: {size: 512, unit: "GB"},
            hdd: [{size: 3.84, unit: "TB", amount: 2, type: "NVME"}],
          },
          contract: {billingCycle: 1, billingFrequency: "MONTH", pricePerFrequency: "512.34", currency: "EUR"},
        ))
      stub_request(:put, "https://api.leaseweb.com/bareMetals/v2/servers/123").to_return(status: 204)

      vmh = run_provider_labels(described_class.assemble("216.22.50.197", provider_name: HostProvider::LEASEWEB_PROVIDER_NAME, server_identifier: "123"))
      expect(vmh.provider_name).to eq(HostProvider::LEASEWEB_PROVIDER_NAME)
      expect(vmh.data_center).to eq("AMS-01-8-9200")
      expect(vmh.inventory).to have_attributes(
        server_model: "HPE RL300",
        cpu: "2x Ampere Altra Max M128-30",
        memory: "512GB",
        storage: "2x 3.84TB NVMe SSD",
        uplink: "10Gbps",
        gpu: nil,
        monthly_price: BigDecimal("512.34"),
        currency: "EUR",
      )
      expect(vmh.assigned_subnets.map { it.cidr.to_s }.sort).to eq(["216.22.15.64/26", "216.22.50.197/32", "2607:f5b7:3:104::/64"])
      # Only the gatewayed main IP is claimed; the routed block and prefix are VM space.
      expect(vmh.assigned_host_addresses.map { it.ip.to_s }).to eq ["216.22.50.197/32"]
      # The block's network and broadcast addresses stay out of the VM pool.
      expect(DB[:ipv4_address].select_order_map(:ip).map(&:to_s)).to eq((65..126).map { "216.22.15.#{it}" })
    end

    it "creates addresses from the leaseweb-eu org with its own key" do
      allow(Config).to receive_messages(
        leaseweb_connection_string: "https://api.leaseweb.com",
        leaseweb_eu_api_key: "eu-key",
      )
      rows = [
        {ip: "212.95.60.214/26", prefixLength: 26, type: "NORMAL_IP", networkType: "PUBLIC", mainIp: true, gateway: "212.95.60.254"},
      ]
      eu = {headers: {"X-Lsw-Auth" => "eu-key"}}
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/456/ips").with(query: {limit: 50, offset: 0}, **eu)
        .to_return(status: 200, body: JSON.generate(ips: rows, _metadata: {totalCount: rows.length}))
      stub_request(:get, "https://api.leaseweb.com/bareMetals/v2/servers/456").with(**eu)
        .to_return(status: 200, body: JSON.generate(
          location: {site: "FRA-10", suite: "2", rack: "11"},
          rack: {capacity: "10G"},
          specs: {
            chassis: "Dell R6615",
            cpu: {type: "AMD EPYC 9354P", quantity: 1},
            ram: {size: 384, unit: "GB"},
            hdd: [{size: 1.92, unit: "TB", amount: 2, type: "NVME"}],
          },
          contract: {billingCycle: 1, billingFrequency: "MONTH", pricePerFrequency: "441.00", currency: "EUR"},
        ))
      stub_request(:put, "https://api.leaseweb.com/bareMetals/v2/servers/456").with(**eu).to_return(status: 204)

      vmh = run_provider_labels(described_class.assemble("212.95.60.214", provider_name: HostProvider::LEASEWEB_EU_PROVIDER_NAME, server_identifier: "456"))
      expect(vmh.provider_name).to eq(HostProvider::LEASEWEB_EU_PROVIDER_NAME)
      expect(vmh.data_center).to eq("FRA-10-2-11")
      expect(vmh.inventory.monthly_price).to eq(BigDecimal("441.00"))
      expect(vmh.assigned_host_addresses.map { it.ip.to_s }).to eq ["212.95.60.214/32"]
    end
  end

  describe "#start" do
    it "hops to create_addresses for a host with a provider" do
      nx = described_class.new(assemble_hetzner_host(install_os: true))
      expect { nx.start }.to hop("create_addresses")
    end

    it "hops to setup_ssh_keys for a host whose provider has no api" do
      st = described_class.assemble("192.168.0.2", provider_name: "other", server_identifier: "1")
      expect { described_class.new(st).start }.to hop("setup_ssh_keys")
    end

    it "hops to install_host_os when assembled with install_os" do
      st = described_class.assemble("192.168.0.2", install_os: true)
      expect { described_class.new(st).start }.to hop("install_host_os")
    end

    it "hops to setup_ssh_keys when not installing the OS" do
      expect { nx.start }.to hop("setup_ssh_keys")
    end
  end

  describe "#install_host_os" do
    it "pushes the Hetzner::InstallOs prog and sets a deadline for a Hetzner host" do
      nx = described_class.new(assemble_hetzner_host(install_os: true))
      expect { nx.install_host_os }.to hop("start", "Hetzner::InstallOs")
      expect(nx.strand.stack.first["deadline_target"]).to eq("setup_ssh_keys")
    end

    it "extends the shorter setup_ssh_keys deadline set by create_addresses" do
      nx = described_class.new(assemble_hetzner_host(install_os: true))
      nx.register_deadline("setup_ssh_keys", 10 * 60, message: "create addresses and pull server info")
      expect { nx.install_host_os }.to hop("start", "Hetzner::InstallOs")
      expect(Time.new(nx.strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 2 * 60 * 60)
    end

    it "hops to setup_ssh_keys without installing when the host is not on Hetzner" do
      st = described_class.assemble("192.168.0.2", install_os: true)
      expect { described_class.new(st).install_host_os }.to hop("setup_ssh_keys")
    end

    it "does not set os_image_filename when install_os is true" do
      nx = described_class.new(assemble_hetzner_host(install_os: true))
      expect { nx.install_host_os }.to hop("start", "Hetzner::InstallOs") { !it.strand_update_args[:stack].first.key?("os_image_filename") }
    end

    it "passes the image filename to Hetzner::InstallOs when install_os is a string" do
      nx = described_class.new(assemble_hetzner_host(install_os: "Debian-1300-trixie-amd64-base.tar.gz"))
      expect { nx.install_host_os }.to hop("start", "Hetzner::InstallOs") { it.strand_update_args[:stack].first["os_image_filename"] == "Debian-1300-trixie-amd64-base.tar.gz" }
    end

    it "returns to setup_ssh_keys once the OS is installed" do
      nx = described_class.new(assemble_hetzner_host(install_os: true))
      expect { nx.install_host_os }.to hop("start", "Hetzner::InstallOs") { it.strand_update_args[:stack].first["link"] == ["Vm::HostNexus", "setup_ssh_keys"] }
    end
  end

  describe "#setup_ssh_keys" do
    it "generates a P-384 keypair if one is not set" do
      expect(Config).to receive(:hetzner_ssh_private_key).and_return(nil)

      expect { nx.setup_ssh_keys }.to hop("bootstrap_rhizome")
      expect(sshable.reload.keys.first.public_key).to start_with("ecdsa-sha2-nistp384 ")
    end

    it "does not generate a keypair if one is already set" do
      expect(Config).to receive(:hetzner_ssh_private_key).and_return(nil)
      keypair = SshKey.generate.keypair
      sshable.update(raw_private_key_1: keypair)
      expect { nx.setup_ssh_keys }.to hop("bootstrap_rhizome")
      expect(sshable.reload.raw_private_key_1).to eq(keypair)
    end

    it "skips if private key is not set" do
      expect(Config).to receive(:hetzner_ssh_private_key).and_return(nil)
      expect(Net::SSH).not_to receive(:start)

      expect { nx.setup_ssh_keys }.to hop("bootstrap_rhizome")
    end

    it "adds a public key if private key is set" do
      root_key = SshKey.generate
      vmhost_key = SshKey.generate
      sshable.update(raw_private_key_1: vmhost_key.keypair)
      test_public_keys = vmhost_key.public_key.to_s

      expect(Config).to receive(:hetzner_ssh_private_key).and_return(root_key.private_key)
      expect(Config).to receive(:hetzner_ssh_private_key_passphrase).and_return("secret")
      expect(Config).to receive(:operator_ssh_public_keys).and_return(nil)
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).with(sshable.host, "root", hash_including(key_data: [root_key.private_key], passphrase: "secret")).and_yield(session)
      expect(session).to receive(:_exec!).with("echo #{test_public_keys.shellescape} > ~/.ssh/authorized_keys").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))

      expect { nx.setup_ssh_keys }.to hop("bootstrap_rhizome")
    end

    it "adds operational keys if set" do
      root_key = SshKey.generate
      vmhost_key = SshKey.generate
      operational_key_1 = SshKey.generate
      operational_key_2 = SshKey.generate
      sshable.update(raw_private_key_1: vmhost_key.keypair)
      test_public_keys = "#{vmhost_key.public_key}\n#{operational_key_1.public_key}\n#{operational_key_2.public_key}"

      expect(Config).to receive(:hetzner_ssh_private_key).and_return(root_key.private_key)
      expect(Config).to receive(:operator_ssh_public_keys).exactly(2).and_return("#{operational_key_1.public_key}\n#{operational_key_2.public_key}")
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).and_yield(session)
      expect(session).to receive(:_exec!).with("echo #{test_public_keys.shellescape} > ~/.ssh/authorized_keys").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))

      expect { nx.setup_ssh_keys }.to hop("bootstrap_rhizome")
    end
  end

  describe "#bootstrap_rhizome" do
    it "pushes a bootstrap rhizome process, returning to check_ip_reachability" do
      expect { nx.bootstrap_rhizome }.to hop("start", "BootstrapRhizome") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("target_folder" => "host", "link" => ["Vm::HostNexus", "check_ip_reachability"])
      }
    end
  end

  describe "#configure_storage_trim" do
    it "pushes the setup program, returning to wait" do
      expect { nx.configure_storage_trim }.to hop("start", "SetupStorageTrim") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("link" => ["Vm::HostNexus", "wait"])
      }
    end
  end

  describe "#enable_csum_guard" do
    it "pushes the setup program to install the guard" do
      expect { nx.enable_csum_guard }.to hop("start", "SetupCsumGuard") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true)
      }
    end

    it "decrements the semaphore and hops to wait once the guard is installed" do
      nx.incr_enable_csum_guard
      nx.strand.retval = {"msg" => "csum guard installed"}
      expect { nx.enable_csum_guard }.to hop("wait")
      expect(vm_host.enable_csum_guard_set?).to be false
    end

    it "decrements the semaphore and hops to wait after a failed install, which paged" do
      nx.incr_enable_csum_guard
      nx.strand.retval = {"msg" => "csum guard install failed"}
      expect { nx.enable_csum_guard }.to hop("wait")
      expect(vm_host.enable_csum_guard_set?).to be false
    end
  end

  describe "#disable_csum_guard" do
    it "pushes the setup program to uninstall the guard" do
      expect { nx.disable_csum_guard }.to hop("start", "SetupCsumGuard") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => false)
      }
    end

    it "decrements the semaphore and hops to wait once the guard is uninstalled" do
      nx.incr_disable_csum_guard
      nx.strand.retval = {"msg" => "csum guard uninstalled"}
      expect { nx.disable_csum_guard }.to hop("wait")
      expect(vm_host.disable_csum_guard_set?).to be false
    end
  end

  describe "#enable_veth_gro" do
    it "pushes the setup program to enable veth GRO" do
      expect { nx.enable_veth_gro }.to hop("start", "SetupVethGro") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true)
      }
    end

    it "decrements the semaphore and hops to wait once veth GRO is installed" do
      nx.incr_enable_veth_gro
      nx.strand.retval = {"msg" => "veth gro installed"}
      expect { nx.enable_veth_gro }.to hop("wait")
      expect(vm_host.enable_veth_gro_set?).to be false
    end

    it "decrements the semaphore and hops to wait after a failed install, which paged" do
      nx.incr_enable_veth_gro
      nx.strand.retval = {"msg" => "veth gro install failed"}
      expect { nx.enable_veth_gro }.to hop("wait")
      expect(vm_host.enable_veth_gro_set?).to be false
    end
  end

  describe "#disable_veth_gro" do
    it "pushes the setup program to disable veth GRO" do
      expect { nx.disable_veth_gro }.to hop("start", "SetupVethGro") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => false)
      }
    end

    it "decrements the semaphore and hops to wait once veth GRO is uninstalled" do
      nx.incr_disable_veth_gro
      nx.strand.retval = {"msg" => "veth gro uninstalled"}
      expect { nx.disable_veth_gro }.to hop("wait")
      expect(vm_host.disable_veth_gro_set?).to be false
    end
  end

  describe "#enable_packet_loss_probe" do
    it "pushes the setup program to enable the packet loss probe" do
      expect { nx.enable_packet_loss_probe }.to hop("start", "SetupPacketLossProbe") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true)
        parent = hop.strand_update_args[:stack][1]
        expect(parent).to include("deadline_target" => "wait", "deadline_message" => "finish setting up packet loss probe")
        expect(Time.new(parent["deadline_at"])).to be_within(5).of(Time.now + 10 * 60)
      }
    end

    it "decrements the semaphore and hops to wait once the probe is installed" do
      nx.incr_enable_packet_loss_probe
      nx.strand.retval = {"msg" => "packet loss probe installed"}
      expect { nx.enable_packet_loss_probe }.to hop("wait")
      expect(vm_host.enable_packet_loss_probe_set?).to be false
    end

    it "decrements the semaphore and hops to wait after a failed install, which paged" do
      nx.incr_enable_packet_loss_probe
      nx.strand.retval = {"msg" => "packet loss probe install failed"}
      expect { nx.enable_packet_loss_probe }.to hop("wait")
      expect(vm_host.enable_packet_loss_probe_set?).to be false
    end
  end

  describe "#disable_packet_loss_probe" do
    it "pushes the setup program to disable the packet loss probe" do
      expect { nx.disable_packet_loss_probe }.to hop("start", "SetupPacketLossProbe") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => false)
        parent = hop.strand_update_args[:stack][1]
        expect(parent).to include("deadline_target" => "wait", "deadline_message" => "finish setting up packet loss probe")
        expect(Time.new(parent["deadline_at"])).to be_within(5).of(Time.now + 10 * 60)
      }
    end

    it "decrements the semaphore and hops to wait once the probe is uninstalled" do
      nx.incr_disable_packet_loss_probe
      nx.strand.retval = {"msg" => "packet loss probe uninstalled"}
      expect { nx.disable_packet_loss_probe }.to hop("wait")
      expect(vm_host.disable_packet_loss_probe_set?).to be false
    end
  end

  describe "#upgrade_ubiblk" do
    let(:version) { Config.vhost_block_backend_version }

    before do
      vm_host.update(arch: "x64")
      nx.incr_upgrade_ubiblk
    end

    it "buds the setup of the latest version when the host doesn't have it" do
      VhostBlockBackend.create(version: "v0.2.2", allocation_weight: 100, vm_host_id: vm_host.id)
      expect { nx.upgrade_ubiblk }.to hop("wait_upgrade_ubiblk")
      child = Strand.first(parent_id: st.id, prog: "Storage::SetupVhostBlockBackend")
      expect(child.stack.first).to include("version" => version, "allocation_weight" => 100, "disable_others" => true)
      expect(vm_host.upgrade_ubiblk_set?).to be false
    end

    it "logs and hops to wait when the host already has the latest version" do
      latest = VhostBlockBackend.create(version:, allocation_weight: 0, vm_host_id: vm_host.id)
      expect(Clog).to receive(:emit).with("Skipping ubiblk upgrade, version already installed", ubiblk_upgrade_skipped: {vm_host_ubid: vm_host.ubid, version:})
      expect { nx.upgrade_ubiblk }.to hop("wait")
      expect(latest.reload.allocation_weight).to eq(0)
      expect(Strand.where(parent_id: st.id)).to be_empty
      expect(vm_host.upgrade_ubiblk_set?).to be false
    end
  end

  describe "#wait_upgrade_ubiblk" do
    it "hops to wait once the setup is done" do
      expect { nx.wait_upgrade_ubiblk }.to hop("wait")
    end

    it "naps while the setup is running" do
      Strand.create(parent_id: st.id, prog: "Storage::SetupVhostBlockBackend", label: "start", lease: Time.now + 10)
      expect { nx.wait_upgrade_ubiblk }.to nap(Strand::REAP_NAP)
    end
  end

  describe "#check_ip_reachability" do
    it "pushes the ip reachability program, returning to prep" do
      expect { nx.check_ip_reachability }.to hop("start", "CheckIpReachability") { it.strand_update_args[:stack].first["link"] == ["Vm::HostNexus", "prep"] }
    end
  end

  describe "#prep" do
    it "starts a number of sub-programs" do
      vm_host.update(net6: "2a01:4f9:2b:35a::/64")

      expect { nx.prep }.to hop("wait_prep")

      child_progs = Strand.where(parent_id: st.id).select_order_map(:prog)
      expect(child_progs).to eq([
        "InstallDnsmasq",
        "LearnCpu",
        "LearnMemory",
        "LearnNetwork",
        "LearnOs",
        "LearnPci",
        "LearnStorage",
        "SetupCsumGuard",
        "SetupKtlsGuard",
        "SetupLogLimits",
        "SetupNftables",
        "SetupNodeExporter",
        "SetupStorageTrim",
        "SetupSysstat",
        "Vm::PrepHost",
      ])
      csum_guard = Strand.first(parent_id: st.id, prog: "SetupCsumGuard")
      expect(csum_guard.stack.first["enable"]).to be true
      ktls_guard = Strand.first(parent_id: st.id, prog: "SetupKtlsGuard")
      expect(ktls_guard.stack.first["enable"]).to be true
    end

    it "sets up the ndp proxy when the host needs ndp" do
      vm_host.update(net6: "2a01:4f9:2b:35a::/64", ndp_needed: true)

      expect { nx.prep }.to hop("wait_prep")

      expect(Strand.where(parent_id: st.id).select_map(:prog)).to include("SetupNdpProxy")
    end

    it "passes format_storage to LearnStorage when assembled with install_os, regardless of provider" do
      st = described_class.assemble("192.168.0.2", install_os: true)
      expect { described_class.new(st).prep }.to hop("wait_prep")
      learn_storage = Strand.where(parent_id: st.id, prog: "LearnStorage").first
      expect(learn_storage.stack.first["format_storage"]).to be true
    end

    it "does not format storage for a host that was not assembled with install_os" do
      expect { nx.prep }.to hop("wait_prep")
      learn_storage = Strand.where(parent_id: st.id, prog: "LearnStorage").first
      expect(learn_storage.stack.first["format_storage"]).to be false
    end
  end

  describe "#os_supports_slices?" do
    it "returns true unless the OS is Ubuntu 22.04" do
      expect(nx.os_supports_slices?("ubuntu-22.04")).to be false
      expect(nx.os_supports_slices?("ubuntu-24.04")).to be true
      expect(nx.os_supports_slices?("ubuntu-26.04")).to be true
      expect(nx.os_supports_slices?("debian-13")).to be true
    end
  end

  describe "#wait_prep" do
    it "updates the vm_host record from the finished programs" do
      Strand.create(parent_id: st.id, prog: "LearnMemory", label: "start", exitval: {"mem_gib" => 1})
      Strand.create(parent_id: st.id, prog: "LearnOs", label: "start", exitval: {"os_version" => "ubuntu-24.04"})
      Strand.create(parent_id: st.id, prog: "LearnCpu", label: "start", exitval: {"arch" => "arm64", "total_sockets" => 2, "total_dies" => 3, "total_cores" => 4, "total_cpus" => 5, "cpu_numa_nodes" => [0, 0, 1, 1, nil], "cpu_cores" => [0, 1, 2, 3, 0]})
      Strand.create(parent_id: st.id, prog: "ArbitraryOtherProg", label: "start", exitval: {})

      expect { nx.wait_prep }.to hop("setup_veth_gro")

      vm_host.reload
      expect(vm_host.total_mem_gib).to eq 1
      expect(vm_host.os_version).to eq "ubuntu-24.04"
      expect(vm_host.arch).to eq "arm64"
      expect(vm_host.total_cores).to eq 4
      expect(vm_host.total_cpus).to eq 5
      expect(vm_host.total_dies).to eq 3
      expect(vm_host.total_sockets).to eq 2
      expect(VmHostCpu.where(vm_host_id: vm_host.id).select_order_map([:cpu_number, :io, :numa_node, :core_number])).to eq [[0, true, 0, 0], [1, false, 0, 1], [2, false, 1, 2], [3, false, 1, 3], [4, true, nil, 0]]
      expect(vm_host.used_cores).to eq 1
    end

    it "makes the io cpus whole cores when a core's hyperthreads are not numbered next to each other" do
      Strand.create(parent_id: st.id, prog: "LearnCpu", label: "start", exitval: {"arch" => "x64", "total_sockets" => 1, "total_dies" => 1, "total_cores" => 4, "total_cpus" => 8, "cpu_numa_nodes" => [0] * 8, "cpu_cores" => [0, 1, 2, 3, 0, 1, 2, 3]})

      expect { nx.wait_prep }.to hop("setup_veth_gro")

      expect(VmHostCpu.where(vm_host_id: vm_host.id, io: true).select_order_map(:cpu_number)).to eq [0, 4]
      expect(vm_host.reload.used_cores).to eq 1
    end

    it "crashes if an expected field is not set for LearnMemory" do
      Strand.create(parent_id: st.id, prog: "LearnMemory", label: "start", exitval: {})
      expect { nx.wait_prep }.to raise_error KeyError, "key not found: \"mem_gib\""
    end

    it "crashes if an expected field is not set for LearnCpu" do
      Strand.create(parent_id: st.id, prog: "LearnCpu", label: "start", exitval: {})
      expect { nx.wait_prep }.to raise_error KeyError, "key not found: \"arch\""
    end

    it "naps if children are not exited yet" do
      Strand.create(parent_id: st.id, prog: "LearnCpu", label: "start", lease: Time.now + 10)
      expect { nx.wait_prep }.to nap(Strand::REAP_NAP)
    end
  end

  describe "#setup_veth_gro" do
    it "pushes the setup program, returning to setup_hugepages" do
      expect { nx.setup_veth_gro }.to hop("start", "SetupVethGro") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true, "link" => ["Vm::HostNexus", "setup_hugepages"])
      }
    end
  end

  describe "#setup_hugepages" do
    it "pushes the hugepage program, returning to setup_storage_backend" do
      expect { nx.setup_hugepages }.to hop("start", "SetupHugepages") { it.strand_update_args[:stack].first["link"] == ["Vm::HostNexus", "setup_storage_backend"] }
    end
  end

  describe "#setup_storage_backend" do
    it "buds the vhost_block_backend program" do
      vm_host.update(arch: "x64")
      expect { nx.setup_storage_backend }.to hop("wait_storage_backend")
      child = Strand.where(parent_id: st.id, prog: "Storage::SetupVhostBlockBackend").first
      expect(child.stack.first).to include("version" => Config.vhost_block_backend_version, "allocation_weight" => 100)
      expect(VhostBlockBackend.where(vm_host_id: vm_host.id).all.map(&:allocation_weight)).to eq([0])
    end
  end

  describe "#wait_storage_backend" do
    it "hops to download_boot_images once the backend is set up" do
      expect { nx.wait_storage_backend }.to hop("download_boot_images")
    end

    it "naps while the backend is being set up" do
      Strand.create(parent_id: st.id, prog: "Storage::SetupVhostBlockBackend", label: "start", lease: Time.now + 10)
      expect { nx.wait_storage_backend }.to nap(Strand::REAP_NAP)
    end
  end

  describe "#download_boot_images" do
    it "pushes the download boot image program" do
      refresh_frame(nx, new_values: {"default_boot_images" => ["ubuntu-jammy", "github-ubuntu-2204"]})
      expect { nx.download_boot_images }.to hop("wait_download_boot_images")
      children = Strand.where(parent_id: st.id, prog: "DownloadBootImage").all
      expect(children.map { it.stack.first["image_name"] }.sort).to eq(["github-ubuntu-2204", "ubuntu-jammy"])
    end
  end

  describe "#wait_download_boot_images" do
    it "hops to patch if all tasks are done" do
      expect { nx.wait_download_boot_images }.to hop("patch")
    end

    it "naps if child strands are still running" do
      Strand.create(parent_id: st.id, prog: "DownloadBootImage", label: "start", lease: Time.now + 10)
      expect { nx.wait_download_boot_images }.to nap(Strand::REAP_NAP)
    end
  end

  describe "#patch" do
    it "runs apply_patches if not running" do
      expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("NotStarted")
      expect(nx.vm_host.sshable).to receive(:d_run).with("apply_patches", "sudo", "bash", "-c", "apt update && apt full-upgrade -y")
      expect { nx.patch }.to nap(60)
    end

    it "runs apply_patches if failed" do
      expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("Failed")
      expect(nx.vm_host.sshable).to receive(:d_run).with("apply_patches", "sudo", "bash", "-c", "apt update && apt full-upgrade -y")
      expect { nx.patch }.to nap(60)
    end

    describe "with a custom_kernel_version" do
      before do
        vm_host.update(os_version: "ubuntu-24.04", arch: "x64")
        expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("NotStarted")
      end

      it "fails without a change on the host when the version is unknown" do
        refresh_frame(nx, new_values: {"custom_kernel_version" => "6.8.0-1.1+ubi0"})
        expect(nx.vm_host.sshable).not_to receive(:d_run)
        expect { nx.patch }.to raise_error(RuntimeError, "No custom kernel 6.8.0-1.1+ubi0 for ubuntu-24.04 x64")
      end

      # stub_const does not work on frozen classes.
      if Config.unfrozen_test?
        describe "in CUSTOM_KERNELS" do
          before do
            stub_const("#{described_class}::CUSTOM_KERNELS", {["ubuntu-24.04", "x64", "6.8.0-1.1+ubi1"] => "abc"})
            refresh_frame(nx, new_values: {"custom_kernel_version" => "6.8.0-1.1+ubi1"})
          end

          it "runs apply_patches with an R2 URL of the kernel" do
            expect(Prog::DownloadBootImage).to receive(:r2_signed_url).with("kernel-ubuntu-24.04-x64-6.8.0-1.1-ubi1.tar.gz").and_return("https://r2.example.com/k")
            expect(nx.vm_host.sshable).to receive(:d_run).with("apply_patches", "sudo", "host/bin/apply-patches",
              stdin: JSON.generate({url: "https://r2.example.com/k", version: "6.8.0-1.1+ubi1", sha256: "abc"}))
            expect { nx.patch }.to nap(60)
          end

          it "fails without a change on the host when the version is not for the host" do
            vm_host.update(arch: "arm64")
            expect(nx.vm_host.sshable).not_to receive(:d_run)
            expect { nx.patch }.to raise_error(RuntimeError, "No custom kernel 6.8.0-1.1+ubi1 for ubuntu-24.04 arm64")
          end
        end
      end

      it "runs remove-custom-kernel when the version is false" do
        refresh_frame(nx, new_values: {"custom_kernel_version" => false})
        expect(nx.vm_host.sshable).to receive(:d_run).with("apply_patches", "sudo", "host/bin/remove-custom-kernel")
        expect { nx.patch }.to nap(60)
      end
    end

    it "naps if in progress" do
      expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("InProgress")
      expect { nx.patch }.to nap(60)
    end

    it "hops to prep_reboot if apply_patches succeeds" do
      expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("Succeeded")
      expect(nx.vm_host.sshable).to receive(:d_clean).with("apply_patches")
      expect { nx.patch }.to hop("prep_reboot")
    end

    describe "when apply_patches succeeds with a custom_kernel_version" do
      before do
        expect(nx.vm_host.sshable).to receive(:d_check).with("apply_patches").and_return("Succeeded")
        expect(nx.vm_host.sshable).to receive(:d_clean).with("apply_patches")
      end

      it "keeps the version if the host installed it" do
        refresh_frame(nx, new_values: {"custom_kernel_version" => "6.8.0-1.1+ubi1"})
        frame = nx.strand.stack[0].dup
        expect { nx.patch }.to hop("prep_reboot")
        expect(nx.strand.stack).to eq([frame])
      end

      it "deletes the version if the host went back to the stock kernel" do
        refresh_frame(nx, new_values: {"custom_kernel_version" => false})
        frame = nx.strand.stack[0].except("custom_kernel_version")
        expect { nx.patch }.to hop("prep_reboot")
        expect(nx.strand.stack).to eq([frame])
      end
    end
  end

  describe "#wait" do
    it "naps" do
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "hops to prep_graceful_reboot when needed" do
      nx.incr_graceful_reboot
      expect { nx.wait }.to hop("prep_graceful_reboot")
    end

    it "hops to prep_reboot when needed" do
      nx.incr_reboot
      expect { nx.wait }.to hop("prep_reboot")
    end

    it "hops to prep_hardware_reset when needed" do
      nx.incr_hardware_reset
      expect { nx.wait }.to hop("prep_hardware_reset")
    end

    it "hops to prep_reinstall_os when requested" do
      refresh_frame(nx, new_values: {"install_os" => true})
      nx.incr_reinstall_os
      expect { nx.wait }.to hop("prep_reinstall_os")
      expect(vm_host.reinstall_os_set?(cached: false)).to be false
    end

    it "fails without install_os when reinstall_os is set" do
      nx.incr_reinstall_os
      expect { nx.wait }.to raise_error(RuntimeError, "BUG: reinstall_os is set but install_os is not")
      expect(vm_host.reinstall_os_set?(cached: false)).to be true
    end

    it "hops to configure_metrics when needed" do
      nx.incr_configure_metrics
      expect { nx.wait }.to hop("configure_metrics")
    end

    it "hops to configure_storage_trim when needed" do
      nx.incr_configure_storage_trim
      expect { nx.wait }.to hop("configure_storage_trim")
      expect(vm_host.configure_storage_trim_set?).to be false
    end

    it "pushes the log limits setup when needed, returning to wait" do
      st.update(label: "wait")
      nx.incr_configure_log_limits
      expect { nx.wait }.to hop("start", "SetupLogLimits") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("link" => ["Vm::HostNexus", "wait"])
      }
      expect(vm_host.configure_log_limits_set?).to be false
    end

    it "hops to enable_csum_guard when needed" do
      nx.incr_enable_csum_guard
      expect { nx.wait }.to hop("enable_csum_guard")
    end

    it "hops to disable_csum_guard when needed" do
      nx.incr_disable_csum_guard
      expect { nx.wait }.to hop("disable_csum_guard")
    end

    it "hops to upgrade_ubiblk when needed" do
      nx.incr_upgrade_ubiblk
      expect { nx.wait }.to hop("upgrade_ubiblk")
    end

    it "enables the checksum guard before disabling it when both are set" do
      nx.incr_enable_csum_guard
      nx.incr_disable_csum_guard
      expect { nx.wait }.to hop("enable_csum_guard")
    end

    it "decrements enable_ktls_guard and pushes the setup program to install the guard" do
      st.update(label: "wait")
      nx.incr_enable_ktls_guard
      expect { nx.wait }.to hop("start", "SetupKtlsGuard") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true, "link" => ["Vm::HostNexus", "wait"])
      }
      expect(vm_host.enable_ktls_guard_set?).to be false
    end

    it "decrements disable_ktls_guard and pushes the setup program to uninstall the guard" do
      st.update(label: "wait")
      nx.incr_disable_ktls_guard
      expect { nx.wait }.to hop("start", "SetupKtlsGuard") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => false, "link" => ["Vm::HostNexus", "wait"])
      }
      expect(vm_host.disable_ktls_guard_set?).to be false
    end

    it "enables the kTLS guard before disabling it when both are set" do
      nx.incr_enable_ktls_guard
      nx.incr_disable_ktls_guard
      expect { nx.wait }.to hop("start", "SetupKtlsGuard") { |hop|
        expect(hop.strand_update_args[:stack].first).to include("enable" => true)
      }
      expect(vm_host.enable_ktls_guard_set?).to be false
      expect(vm_host.disable_ktls_guard_set?).to be true
    end

    it "hops to enable_veth_gro when needed" do
      nx.incr_enable_veth_gro
      expect { nx.wait }.to hop("enable_veth_gro")
    end

    it "hops to disable_veth_gro when needed" do
      nx.incr_disable_veth_gro
      expect { nx.wait }.to hop("disable_veth_gro")
    end

    it "enables veth GRO before disabling it when both are set" do
      nx.incr_enable_veth_gro
      nx.incr_disable_veth_gro
      expect { nx.wait }.to hop("enable_veth_gro")
    end

    it "hops to enable_packet_loss_probe when needed" do
      nx.incr_enable_packet_loss_probe
      expect { nx.wait }.to hop("enable_packet_loss_probe")
    end

    it "hops to disable_packet_loss_probe when needed" do
      nx.incr_disable_packet_loss_probe
      expect { nx.wait }.to hop("disable_packet_loss_probe")
    end

    it "enables the packet loss probe before disabling it when both are set" do
      nx.incr_enable_packet_loss_probe
      nx.incr_disable_packet_loss_probe
      expect { nx.wait }.to hop("enable_packet_loss_probe")
    end

    it "hops to unavailable based on the host's available status" do
      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(false)
      expect { nx.wait }.to hop("unavailable")

      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("someboot")
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "restarts the VMs when a checkup finds a reachable host had an out-of-band reboot" do
      nx.incr_checkup
      vm_host.update(last_boot_id: "oldboot")
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("newboot")
      expect { nx.wait }.to hop("start_slices")
      expect(vm_host.reload.last_boot_id).to eq("newboot")
      expect(Page.from_tag_parts("LastBootIDDiscrepancy", vm_host.ubid).resource_id).to eq(vm_host.id)
    end

    context "when patch set" do
      before { nx.incr_patch }

      it "hops to patch if there are no VMs" do
        expect { nx.wait }.to hop("patch")
          .and change { nx.vm_host.allocation_state }.from("unprepared").to("draining")
          .and change { nx.graceful_reboot_set? }.from(false).to(true)
      end

      it "naps if there are VMs" do
        create_vm(vm_host_id: nx.vm_host.id)

        expect { nx.wait }.to nap(60)
          .and change { nx.strand.stack[0]["accepting_before_patch"] }.from(nil).to(true)
          .and change { nx.vm_host.allocation_state }.from("unprepared").to("draining")
      end

      it "does not set graceful_reboot if host is already draining" do
        nx.vm_host.allocation_state = "draining"

        expect { nx.wait }.to hop("patch")
          .and not_change { nx.graceful_reboot_set? }
          .and change { nx.patch_set? }.from(true).to(false)
          .and change { nx.strand.stack[0]["deadline_target"] }.from(nil).to("prep_reboot")
        expect(Time.new(nx.strand.stack[0]["deadline_at"])).to be_within(5).of(Time.now + 600)
      end

      it "hops to patch instead of graceful reboot when both are set" do
        vm_host.update(allocation_state: "draining")
        nx.incr_graceful_reboot

        expect { nx.wait }.to hop("patch")
          .and change { nx.patch_set? }.from(true).to(false)
        expect(nx.graceful_reboot_set?).to be true
      end

      it "sets graceful_restart semaphore if host was in accepting before patch" do
        nx.vm_host.allocation_state = "draining"
        refresh_frame(nx, new_values: {"accepting_before_patch" => true})

        expect { nx.wait }.to hop("patch")
          .and change { nx.patch_set? }.from(true).to(false)
          .and change { nx.graceful_reboot_set? }.from(false).to(true)
          .and change { nx.strand.stack[0]["deadline_target"] }.from(nil).to("prep_reboot")
        expect(Time.new(nx.strand.stack[0]["deadline_at"])).to be_within(5).of(Time.now + 600)
      end
    end
  end

  describe "#unavailable" do
    it "hops to prep_graceful_reboot when needed" do
      nx.incr_graceful_reboot
      expect { nx.unavailable }.to hop("prep_graceful_reboot")
    end

    it "hops to prep_reboot when needed" do
      nx.incr_reboot
      expect { nx.unavailable }.to hop("prep_reboot")
    end

    it "hops to prep_hardware_reset when needed" do
      nx.incr_hardware_reset
      expect { nx.unavailable }.to hop("prep_hardware_reset")
    end

    it "hops to prep_reinstall_os when requested" do
      refresh_frame(nx, new_values: {"install_os" => true, "deadline_notified" => true})
      nx.incr_reinstall_os
      expect { nx.unavailable }.to hop("prep_reinstall_os")
      expect(nx.strand.stack.first).not_to have_key("deadline_notified")
    end

    it "registers a short deadline if host is unavailable" do
      expect(nx).to receive(:register_deadline).with("wait", 90, message: "become available")
      expect(nx).to receive(:available?).and_return(false)
      expect { nx.unavailable }.to nap(30)
    end

    it "drains, provisions spare runners, and gracefully reboots a github runner host with a bad clock source" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      project = Project.create(name: "customer")
      installation = GithubInstallation.create(installation_id: 123, name: "ubicloud", type: "Organization", project_id: project.id)
      runner_vm = create_vm(vm_host_id: vm_host.id)
      runner = GithubRunner.create(installation_id: installation.id, repository_name: "ubicloud/test", label: "ubicloud", vm_id: runner_vm.id, location_id: vm_host.location_id)
      Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait")
      session = Net::SSH::Connection::Session.allocate
      expect(nx).to receive(:available?).and_return(false)
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("hpet acpi_pm \n", 0))

      expect { nx.unavailable }.to hop("prep_graceful_reboot")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(vm_host.graceful_reboot_set?).to be true
      expect(nx.clock_source_reboot).to be true
      expect(nx.accepting_before_clock_source_reboot).to be true
      expect(runner.reload.spare_runner_provisioned_set?(cached: false)).to be true
      expect(GithubRunner.count).to eq(2)
    end

    it "does not reboot a github runner host with a bad clock source while a patch is pending" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "accepting")
      nx.incr_patch
      expect(nx).to receive(:available?).and_return(false)
      expect(sshable).not_to receive(:connect)

      expect { nx.unavailable }.to nap(30)
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(vm_host.graceful_reboot_set?).to be false
      expect(nx.clock_source_reboot).to be_nil
    end

    it "keeps an operator-drained github runner host draining after a clock source reboot" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "draining")
      session = Net::SSH::Connection::Session.allocate
      expect(nx).to receive(:available?).and_return(false)
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("hpet acpi_pm \n", 0))

      expect { nx.unavailable }.to hop("prep_graceful_reboot")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(nx.accepting_before_clock_source_reboot).to be_nil
    end

    it "does not reboot a github runner host with a healthy clock source" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      session = Net::SSH::Connection::Session.allocate
      expect(nx).to receive(:available?).and_return(false)
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect { nx.unavailable }.to nap(30)
      expect(vm_host.reload.allocation_state).not_to eq("draining")
      expect(vm_host.graceful_reboot_set?).to be false
    end

    it "does not reboot again if the clock source is still unhealthy after a reboot" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID)
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      expect(nx).to receive(:available?).and_return(false)
      expect { nx.unavailable }.to nap(30)
      expect(vm_host.reload.allocation_state).not_to eq("draining")
      expect(vm_host.graceful_reboot_set?).to be false
    end

    it "moves a draining host back to accepting once the clock source is healthy" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "draining", last_boot_id: "boot-id")
      refresh_frame(nx, new_values: {"clock_source_reboot" => true, "accepting_before_clock_source_reboot" => true})
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.unavailable }.to hop("wait")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(nx.clock_source_reboot).to be_nil
      expect(nx.accepting_before_clock_source_reboot).to be_nil
    end

    it "keeps an operator-drained host draining once the clock source is healthy" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "draining", last_boot_id: "boot-id")
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.unavailable }.to hop("wait")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(nx.clock_source_reboot).to be_nil
    end

    it "does not move a non-draining host to accepting after a clock source reboot" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "accepting", last_boot_id: "boot-id")
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.unavailable }.to hop("wait")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(nx.clock_source_reboot).to be_nil
    end

    it "does not move a draining host to accepting while a patch is pending after a clock source reboot" do
      vm_host.update(location_id: Location::GITHUB_RUNNERS_ID, allocation_state: "draining", last_boot_id: "boot-id")
      nx.incr_patch
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.unavailable }.to hop("wait")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(nx.clock_source_reboot).to be true
    end

    it "checks the boot_id, repopulates its vms' nics that skipped a rekey and hops to wait if an available host did not reboot" do
      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(true)
      vm_host.update(last_boot_id: "boot-id")
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      ps = PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "10.0.0.0/26", state: "waiting", project_id: Project.create(name: "test").id)
      nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "nic").subject
      nic.update(vm_id: create_vm(vm_host_id: vm_host.id).id)
      nic.incr_rekey_skipped
      not_skipped_nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "not-skipped-nic").subject
      not_skipped_nic.update(vm_id: create_vm(vm_host_id: vm_host.id).id)
      other_host_nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "other-host-nic").subject
      other_host_nic.update(vm_id: create_vm(vm_host_id: create_vm_host.id).id)
      other_host_nic.incr_rekey_skipped
      expect { nx.unavailable }.to hop("wait")
      expect(nx.checkup_set?).to be false
      expect(Semaphore.where(name: "repopulate").select_map(:strand_id)).to eq [nic.id]
    end

    it "restarts the VMs when an available host had an out-of-band reboot" do
      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(true)
      vm_host.update(last_boot_id: "oldboot")
      expect(nx).to receive(:get_boot_id).and_return("newboot")
      expect { nx.unavailable }.to hop("start_slices")
      expect(vm_host.reload.last_boot_id).to eq("newboot")
      expect(nx.checkup_set?).to be false
      page = Page.first
      expect(page.summary).to eq("Recorded last_boot_id of #{vm_host.ubid} differs from the actual boot_id; treating as an out-of-band reboot and restarting its VMs")
      expect(page.resource_id).to eq(vm_host.id)
    end
  end

  describe "#destroy" do
    it "updates allocation state and naps" do
      vm_host.update(allocation_state: "accepting")
      expect { nx.destroy }.to nap(5)
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "waits draining" do
      vm_host.update(allocation_state: "draining")
      create_vm(vm_host_id: vm_host.id)
      expect(Clog).to receive(:emit).with("Cannot destroy the vm host with active virtual machines, first clean them up", vm_host).and_call_original
      expect { nx.destroy }.to nap(15)
    end

    it "deletes and exits, resolving host-keyed pages" do
      vm_host.update(allocation_state: "draining")
      Prog::PageNexus.assemble("#{vm_host.ubid} IPv6 DNS egress failing", ["VmHostDnsEgressIpv6", vm_host.id], vm_host.ubid, resource_id: vm_host.id, severity: "warning")
      Prog::PageNexus.assemble("#{vm_host.ubid} kernel tainted (oops): investigate", ["VmHostKernelTainted", vm_host.id], vm_host.ubid, resource_id: vm_host.id, severity: "warning")
      Prog::PageNexus.assemble("Invalid GitHub runner metrics on #{vm_host.ubid}", vm_host.github_runner_metrics_page_tag, vm_host.ubid, resource_id: vm_host.id)
      Prog::PageNexus.assemble("#{vm_host.ubid} could not install the packet loss probe", ["PacketLossProbeFailed", vm_host.id], vm_host.ubid, resource_id: vm_host.id, severity: "warning")
      pages = [Page.from_tag_parts("VmHostDnsEgressIpv6", vm_host.id), Page.from_tag_parts("VmHostKernelTainted", vm_host.id), Page.from_tag_parts("GithubRunnerMetricsInvalid", vm_host.id), Page.from_tag_parts("PacketLossProbeFailed", vm_host.id)]
      expect(vm_host).to receive(:destroy)
      expect(sshable).to receive(:destroy)
      expect { nx.destroy }.to exit({"msg" => "vm host deleted"})
      expect(pages.map { it.resolve_set?(cached: false) }).to eq([true, true, true, true])
    end
  end

  describe "host graceful reboot" do
    it "prep_graceful_reboot sets allocation_state to draining if it is in accepting" do
      vm_host.update(allocation_state: "accepting")
      create_vm(vm_host_id: vm_host.id)
      expect { nx.prep_graceful_reboot }.to nap(30)
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "prep_graceful_reboot does not change allocation_state if it is already draining" do
      vm_host.update(allocation_state: "draining")
      create_vm(vm_host_id: vm_host.id)
      expect { nx.prep_graceful_reboot }.to nap(30)
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "prep_graceful_reboot fails if not in accepting or draining state" do
      vm_host.update(allocation_state: "unprepared")
      expect { nx.prep_graceful_reboot }.to raise_error(RuntimeError)
    end

    it "prep_graceful_reboot transitions to prep_reboot if there are no VMs" do
      vm_host.update(allocation_state: "draining")
      expect { nx.prep_graceful_reboot }.to hop("prep_reboot")
    end

    it "prep_graceful_reboot hops to wait if a patch is pending" do
      vm_host.update(allocation_state: "draining")
      nx.incr_patch
      expect { nx.prep_graceful_reboot }.to hop("wait")
    end

    it "prep_graceful_reboot transitions to nap if there are VMs" do
      vm_host.update(allocation_state: "draining")
      create_vm(vm_host_id: vm_host.id)
      expect { nx.prep_graceful_reboot }.to nap(30)
    end
  end

  describe "configure metrics" do
    it "configures the metrics and hops to wait" do
      expect(sshable).to receive(:_cmd).with("mkdir -p /home/rhizome/host/metrics")
      expect(sshable).to receive(:_cmd).with("tee /home/rhizome/host/metrics/config.json > /dev/null", stdin: vm_host.metrics_config.to_json)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/vmhost-metrics.service > /dev/null", stdin: "[Unit]\nDescription=VmHost Metrics Collection\nAfter=network-online.target\n\n[Service]\nType=oneshot\nUser=rhizome\nExecStart=/home/rhizome/common/bin/metrics-collector /home/rhizome/host/metrics\nStandardOutput=journal\nStandardError=journal\n")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/vmhost-metrics.timer > /dev/null", stdin: "[Unit]\nDescription=Run VmHost Metrics Collection Periodically\n\n[Timer]\nOnBootSec=30s\nOnUnitActiveSec=30s\nAccuracySec=1s\n\n[Install]\nWantedBy=timers.target\n")
      expect(sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now vmhost-metrics.timer")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-nvme-write-metrics")
      expect { nx.configure_metrics }.to hop("wait")
    end
  end

  describe "host reboot" do
    it "prep_reboot transitions to reboot" do
      expect(nx).to receive(:get_boot_id).and_return("xyz")
      vm1 = create_vm(vm_host_id: vm_host.id, name: "vm1")
      vm2 = create_vm(vm_host_id: vm_host.id, name: "vm2")
      vm3 = create_vm(vm_host_id: vm_host.id, name: "vm3", display_state: "deleting")
      nx.incr_reboot
      expect(nx.reboot_set?).to be true
      expect { nx.prep_reboot }.to hop("reboot")
      expect(vm_host.reload.last_boot_id).to eq("xyz")
      expect(vm1.reload.display_state).to eq("rebooting")
      expect(vm2.reload.display_state).to eq("rebooting")
      expect(vm3.reload.display_state).to eq("deleting")
      expect(nx.reboot_set?).to be false
    end

    it "hops to prep_hardware_reset when needed, before checking other semaphores" do
      nx.incr_hardware_reset
      expect { nx.reboot }.to hop("prep_hardware_reset")
    end

    it "reboot naps if host sshable is not available" do
      refresh_frame(nx, new_values: {"last_label_changed_at" => st.time_string(Time.now - 60)})
      expect(sshable).to receive(:available?).and_return(false)

      expect { nx.reboot }.to nap(30)
    end

    describe "when the host does not come back after the reboot" do
      before do
        refresh_frame(nx, new_values: {"last_label_changed_at" => st.time_string(Time.now - 11 * 60)})
        HostProvider.create do |hp|
          hp.id = vm_host.id
          hp.provider_name = HostProvider::HETZNER_PROVIDER_NAME
          hp.server_identifier = "1"
        end
        vm_host.update(allocation_state: "draining")
        expect(sshable).to receive(:available?).and_return(false)
      end

      it "hops to prep_hardware_reset one time" do
        expect(Clog).to receive(:emit).with("Hardware reset after failed reboot", {hardware_reset_after_failed_reboot: {vm_host: vm_host.ubid}}).and_call_original
        expect { nx.reboot }.to hop("prep_hardware_reset")
        expect(nx.hardware_reset_after_reboot).to be true
      end

      it "naps if the hardware reset was already done" do
        refresh_frame(nx, new_values: {"hardware_reset_after_reboot" => true})
        expect { nx.reboot }.to nap(30)
      end

      it "naps if the host has no provider api" do
        vm_host.provider.destroy
        vm_host.refresh
        expect { nx.reboot }.to nap(30)
      end

      it "naps if the host is not draining" do
        vm_host.update(allocation_state: "accepting")
        expect { nx.reboot }.to nap(30)
      end

      it "naps if the host has vms" do
        create_vm(vm_host_id: vm_host.id)
        expect { nx.reboot }.to nap(30)
      end
    end

    it "reboot naps if reboot-host returns empty string" do
      expect(sshable).to receive(:available?).and_return(true)
      vm_host.update(last_boot_id: "xyz")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/reboot-host xyz").and_return ""

      expect { nx.reboot }.to nap(30)
    end

    it "reboot updates last_boot_id and hops to verify_hugepages" do
      refresh_frame(nx, new_values: {"hardware_reset_after_reboot" => true})
      expect(sshable).to receive(:available?).and_return(true)
      vm_host.update(last_boot_id: "xyz")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/reboot-host xyz").and_return "pqr\n"

      expect { nx.reboot }.to hop("verify_hugepages")
      expect(vm_host.reload.last_boot_id).to eq("pqr")
      expect(nx.strand.stack.first).not_to have_key("hardware_reset_after_reboot")
    end

    it "brings VMs back up end-to-end after an out-of-band reboot" do
      vm = create_vm(vm_host_id: vm_host.id, memory_gib: 1)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      vm_host.update(last_boot_id: "oldboot", allocation_state: "accepting")

      # A healthy host in unavailable whose boot_id changed rebooted out-of-band;
      # we jump straight to restarting the VMs, skipping the fresh-reboot verify checks.
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:get_boot_id).and_return("newboot")
      expect { nx.unavailable }.to hop("start_slices")
      expect(vm_host.reload.last_boot_id).to eq("newboot")

      expect { nx.start_slices }.to hop("start_vms")
      expect { nx.start_vms }.to hop("configure_metrics")

      # The VM was signaled to restart, exactly as on a requested reboot.
      expect(vm.start_after_host_reboot_set?(cached: false)).to be true
    end

    it "start_slices starts slices" do
      slice1 = create_vm_host_slice(vm_host_id: vm_host.id, name: "standard1")
      slice2 = create_vm_host_slice(vm_host_id: vm_host.id, name: "standard2")
      Strand.create(id: slice1.id, prog: "Vm::VmHostSliceNexus", label: "wait")
      Strand.create(id: slice2.id, prog: "Vm::VmHostSliceNexus", label: "wait")
      expect { nx.start_slices }.to hop("start_vms")
      expect(slice1.start_after_host_reboot_set?).to be true
      expect(slice2.start_after_host_reboot_set?).to be true
    end

    it "start_vms starts vms & becomes accepting & hops to configure_metrics if unprepared" do
      vm_host.update(allocation_state: "unprepared")
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect(nx.strand.stack.first.keys).to include("install_os", "default_boot_images", "vhost_block_backend_version")
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(vm_host.enable_packet_loss_probe_set?).to be true
      expect(vm.start_after_host_reboot_set?).to be true
      expect(nx.strand.stack.first.keys).not_to include("install_os", "default_boot_images", "vhost_block_backend_version")
    end

    it "start_vms drops the setup keys and hops to configure_metrics if accepting" do
      vm_host.update(allocation_state: "accepting")
      refresh_frame(nx, new_values: {"install_os" => true, "default_boot_images" => ["ubuntu-jammy"], "vhost_block_backend_version" => "v0.7.0"})
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(nx.strand.stack.first.keys).not_to include("install_os", "default_boot_images", "vhost_block_backend_version")
    end

    it "start_vms starts vms & becomes accepting & hops to configure_metrics if was draining and in graceful reboot" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(nx.clock_source_reboot).to be_nil
    end

    it "start_vms hops to unavailable without accepting if the clock source is still unhealthy after reboot" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      session = Net::SSH::Connection::Session.allocate
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("hpet acpi_pm \n", 0))
      expect(Clog).to receive(:emit).with("unexpected clock source", {unexpected_clock_source: {vm_host_ubid: vm_host.ubid, clock_source: "hpet acpi_pm"}}).and_call_original.ordered
      expect(Clog).to receive(:emit).with("GitHub runner host still has an unhealthy clock source after reboot", {github_runner_host_clock_source: {vm_host_ubid: vm_host.ubid}}).and_call_original.ordered
      expect { nx.start_vms }.to hop("unavailable")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(vm_host.graceful_reboot_set?).to be false
      expect(nx.clock_source_reboot).to be true
    end

    it "start_vms accepts and clears the clock source reboot flag when the clock source is healthy after reboot" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      refresh_frame(nx, new_values: {"clock_source_reboot" => true, "accepting_before_clock_source_reboot" => true})
      session = Net::SSH::Connection::Session.allocate
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(nx.clock_source_reboot).to be_nil
      expect(nx.accepting_before_clock_source_reboot).to be_nil
    end

    it "start_vms keeps an operator-drained host draining when the clock source is healthy after reboot" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      refresh_frame(nx, new_values: {"clock_source_reboot" => true})
      session = Net::SSH::Connection::Session.allocate
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(nx.clock_source_reboot).to be_nil
    end

    it "start_vms raises if the clock source cannot be checked after reboot" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      refresh_frame(nx, new_values: {"clock_source_reboot" => true, "accepting_before_clock_source_reboot" => true})
      expect(sshable).to receive(:connect).and_raise(Sshable::SshError.new("ssh failed", "", "", nil, nil))
      expect { nx.start_vms }.to raise_error(Sshable::SshError)
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "start_vms starts vms & hops to configure_metrics if was draining and in graceful reboot and not in patch" do
      vm_host.update(allocation_state: "draining")
      nx.incr_graceful_reboot
      nx.incr_patch
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(vm_host.graceful_reboot_set?).to be true
    end

    it "start_vms starts vms & raises if not in draining and in graceful reboot" do
      vm_host.update(allocation_state: "accepting")
      nx.incr_graceful_reboot
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect { nx.start_vms }.to raise_error(RuntimeError)
    end

    it "start_vms starts vms & hops to configure_metrics if accepting" do
      vm_host.update(allocation_state: "accepting")
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect { nx.start_vms }.to hop("configure_metrics")
      expect(vm_host.enable_packet_loss_probe_set?).to be false
    end

    it "start_vms starts vms & hops to configure_metrics if draining" do
      vm_host.update(allocation_state: "draining")
      vm = create_vm(vm_host_id: vm_host.id)
      Strand.create(id: vm.id, prog: "Vm::Nexus", label: "wait")
      expect { nx.start_vms }.to hop("configure_metrics")
    end

    it "can get boot id" do
      expect(sshable).to receive(:_cmd).with("cat /proc/sys/kernel/random/boot_id").and_return("xyz\n")
      expect(nx.get_boot_id).to eq("xyz")
    end
  end

  describe "host hardware reset" do
    it "prep_hardware_reset transitions to hardware_reset" do
      vm1 = create_vm(vm_host_id: vm_host.id, name: "vm1", display_state: "running")
      vm2 = create_vm(vm_host_id: vm_host.id, name: "vm2", display_state: "running")
      vm3 = create_vm(vm_host_id: vm_host.id, name: "vm3", display_state: "deleting")
      expect { nx.prep_hardware_reset }.to hop("hardware_reset")
      expect(vm1.reload.display_state).to eq("rebooting")
      expect(vm2.reload.display_state).to eq("rebooting")
      expect(vm3.reload.display_state).to eq("deleting")
    end

    it "prep_hardware_reset extends the reboot deadline" do
      refresh_frame(nx, new_values: {"deadline_target" => "wait", "deadline_at" => st.time_string(Time.now + 60), "deadline_message" => "finish rebooting"})
      expect { nx.prep_hardware_reset }.to hop("hardware_reset")
      expect(Time.new(nx.strand.stack.first["deadline_at"])).to be_within(60).of(Time.now + 20 * 60)
      expect(nx.strand.stack.first["deadline_message"]).to eq("finish hardware reset")
    end

    it "hardware_reset transitions to reboot if is in draining state" do
      vm_host.update(allocation_state: "draining")
      expect(vm_host).to receive(:hardware_reset)
      expect { nx.hardware_reset }.to hop("reboot")
    end

    it "hardware_reset transitions to reboot if is not in draining state but has no vms" do
      vm_host.update(allocation_state: "accepting")
      expect(vm_host).to receive(:hardware_reset)
      expect { nx.hardware_reset }.to hop("reboot")
    end

    it "hardware_reset fails if has vms and is not in draining state" do
      vm_host.update(allocation_state: "accepting")
      create_vm(vm_host_id: vm_host.id)
      expect { nx.hardware_reset }.to raise_error RuntimeError, "Host has VMs and is not in draining state"
    end
  end

  describe "#prep_reinstall_os" do
    it "drains and naps while a VM row remains" do
      vm_host.update(allocation_state: "accepting")
      create_vm(vm_host_id: vm_host.id, display_state: "deleting")
      StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id1"])

      expect { nx.prep_reinstall_os }.to nap(30)
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(vm_host.storage_devices_dataset.count).to eq(1)
      expect(nx.strand.stack.first["deadline_target"]).to eq("create_addresses")
    end

    it "naps while a slice remains" do
      create_vm_host_slice(vm_host_id: vm_host.id)

      expect { nx.prep_reinstall_os }.to nap(30)
    end

    it "destroys the host's learned records, marks it unprepared, and prepares the frame" do
      vm_host.update(allocation_state: "draining", arch: "x64", packet_loss_probe_peer_ids: Sequel.pg_array([vm_host.id], :uuid))
      StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-random-id1"])
      create_vhost_block_backend(vm_host_id: vm_host.id)
      VmHostCpu.create(vm_host_id: vm_host.id, cpu_number: 0, io: true)
      BootImage.create(vm_host_id: vm_host.id, name: "ubuntu-jammy", version: "20240319", activated_at: nil, size_gib: 0)
      BootImage.create(vm_host_id: vm_host.id, name: "ubuntu-jammy", version: "20250508", activated_at: Time.now, size_gib: 0)
      BootImage.create(vm_host_id: vm_host.id, name: "ubuntu-noble", version: "20250502.1", activated_at: nil, size_gib: 0)
      BootImage.create(vm_host_id: vm_host.id, name: "retired-image", version: "1", activated_at: Time.now, size_gib: 0)
      refresh_frame(nx, new_values: {"install_os" => "Debian-1305-trixie-amd64-base.tar.zst"})

      expect { nx.prep_reinstall_os }.to hop("reinstall_os")

      expect(vm_host.vhost_block_backends_dataset.empty?).to be true
      expect(vm_host.boot_images_dataset.empty?).to be true
      expect(vm_host.storage_devices_dataset.empty?).to be true
      expect(vm_host.cpus_dataset.empty?).to be true
      expect(DeletedRecord.where(model_name: "StorageDevice").count).to eq(1)
      expect(vm_host.reload.allocation_state).to eq("unprepared")
      expect(vm_host.packet_loss_probe_peer_ids).to be_nil
      expect(nx.strand.stack.first).to include(
        "install_os" => "Debian-1305-trixie-amd64-base.tar.zst",
        "default_boot_images" => ["ubuntu-jammy", "ubuntu-noble"],
        "vhost_block_backend_version" => Config.vhost_block_backend_version,
        "deadline_target" => "create_addresses",
      )
    end
  end

  describe "#reinstall_os" do
    let(:st) { assemble_hetzner_host }

    def encrypted_root_key
      Dir.mktmpdir do |d|
        key_path = File.join(d, "key")
        _, stderr, status = Open3.capture3("ssh-keygen", "-q", "-t", "ed25519", "-N", "secret", "-f", key_path)
        raise "ssh-keygen failed: #{stderr}" unless status.success?

        [File.read(key_path), File.read("#{key_path}.pub")]
      end
    end

    it "enables rescue with the root key and hops to reset_for_reinstall" do
      root_key = SshKey.new(Ed25519::SigningKey.generate)
      fingerprint = OpenSSL::Digest::MD5.hexdigest(Base64.decode64(root_key.public_key.split(" ")[1])).scan(/../).join(":")
      rescue_stub = stub_request(:post, "https://robot-ws.your-server.de/boot/1/rescue").with(body: URI.encode_www_form(os: "linux", authorized_key: fingerprint)).to_return(status: 200, body: "{}")
      expect(Config).to receive(:hetzner_ssh_private_key).once.and_return(root_key.private_key)

      expect { nx.reinstall_os }.to hop("reset_for_reinstall")
      expect(rescue_stub).to have_been_requested.once
    end

    it "enables rescue with a passphrase-protected root key and hops to reset_for_reinstall" do
      private_key, public_key = encrypted_root_key
      fingerprint = OpenSSL::Digest::MD5.hexdigest(Base64.decode64(public_key.split(" ")[1])).scan(/../).join(":")
      rescue_stub = stub_request(:post, "https://robot-ws.your-server.de/boot/1/rescue").with(body: URI.encode_www_form(os: "linux", authorized_key: fingerprint)).to_return(status: 200, body: "{}")
      expect(Config).to receive(:hetzner_ssh_private_key).once.and_return(private_key)
      expect(Config).to receive(:hetzner_ssh_private_key_passphrase).once.and_return("secret")

      expect { nx.reinstall_os }.to hop("reset_for_reinstall")
      expect(rescue_stub).to have_been_requested.once
    end

    it "raises when the root key passphrase is missing" do
      private_key, = encrypted_root_key
      expect(Config).to receive(:hetzner_ssh_private_key).once.and_return(private_key)
      expect(Config).to receive(:hetzner_ssh_private_key_passphrase).once.and_return(nil)

      expect { nx.reinstall_os }.to raise_error(Net::SSH::Authentication::ED25519::OpenSSHPrivateKeyLoader::DecryptError, "Passphrase required for encrypted private key")
    end
  end

  describe "#reset_for_reinstall" do
    let(:st) { assemble_hetzner_host }

    it "resets the host and hops to start" do
      reset_stub = stub_request(:post, "https://robot-ws.your-server.de/reset/1").with(body: "type=hw").to_return(status: 200, body: "{}")

      expect { nx.reset_for_reinstall }.to hop("start")
      expect(reset_stub).to have_been_requested.once
    end
  end

  describe "#verify_hugepages" do
    it "fails if hugepagesize!=1G" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo").and_return("Hugepagesize: 2048 kB\n")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Couldn't set hugepage size to 1G"
    end

    it "fails if total hugepages couldn't be extracted" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo").and_return("Hugepagesize: 1048576 kB\n")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Couldn't extract total hugepage count"
    end

    it "fails if free hugepages couldn't be extracted" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 5")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Couldn't extract free hugepage count"
    end

    it "fails if available memory couldn't be extracted" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 5\nHugePages_Free: 2")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Couldn't extract available memory"
    end

    it "fails if hugepages leave too little memory for the host OS" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 120\nHugePages_Free: 120\nMemAvailable: 76148 kB")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Insufficient memory left for the host OS"
    end

    it "fails if not enough hugepages for VMs" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 2\nHugePages_Free: 2\nMemAvailable: 4194304 kB")
      create_vm(vm_host_id: vm_host.id, name: "vm1", memory_gib: 1)
      create_vm(vm_host_id: vm_host.id, name: "vm2", memory_gib: 2)
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Not enough hugepages for VMs"
    end

    it "fails if hugepages are already in use" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 10\nHugePages_Free: 5\nMemAvailable: 4194304 kB")
      expect { nx.verify_hugepages }.to raise_error RuntimeError, "Hugepages are already in use"
    end

    it "calculates used memory for slices and hops" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 10\nHugePages_Free: 10\nMemAvailable: 4194304 kB")
      vm_host.update(accepts_slices: true)
      create_vm_host_slice(vm_host_id: vm_host.id, name: "standard1", total_memory_gib: 2)
      create_vm_host_slice(vm_host_id: vm_host.id, name: "standard2", total_memory_gib: 3)
      expect { nx.verify_hugepages }.to hop("start_slices")
      expect(vm_host.reload.total_hugepages_1g).to eq(10)
      expect(vm_host.used_hugepages_1g).to eq(5)
    end

    it "updates vm_host with hugepage stats and hops" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 10\nHugePages_Free: 10\nMemAvailable: 4194304 kB")
      create_vm(vm_host_id: vm_host.id, name: "vm1", memory_gib: 1)
      create_vm(vm_host_id: vm_host.id, name: "vm2", memory_gib: 2)
      expect { nx.verify_hugepages }.to hop("start_slices")
      expect(vm_host.reload.total_hugepages_1g).to eq(10)
      expect(vm_host.used_hugepages_1g).to eq(3)
    end

    it "does not count VMs being destroyed, so a destroy racing host reboot cannot leak hugepages" do
      expect(sshable).to receive(:_cmd).with("cat /proc/meminfo")
        .and_return("Hugepagesize: 1048576 kB\nHugePages_Total: 10\nHugePages_Free: 10\nMemAvailable: 4194304 kB")
      create_vm(vm_host_id: vm_host.id, name: "vm1", memory_gib: 1)
      # vm2 is mid-destroy: it already subtracted its 2G from the host in its own
      # transaction, but its row survives until final_clean_up. Re-counting it here
      # would clobber that decrement and leak 2G of hugepage accounting.
      create_vm(vm_host_id: vm_host.id, name: "vm2", memory_gib: 2, display_state: "deleting")
      expect { nx.verify_hugepages }.to hop("start_slices")
      expect(vm_host.reload.used_hugepages_1g).to eq(1)
    end
  end

  describe "#available?" do
    it "returns the available status when disks are healthy" do
      expect(sshable).to receive(:connect).and_return(nil)
      expect(vm_host).to receive(:perform_health_checks).and_return(true)
      expect(nx.available?).to be true
    end

    it "returns the available status when disks are not healthy" do
      expect(sshable).to receive(:connect).and_return(nil)
      allow(vm_host).to receive(:perform_health_checks).and_return(false)
      expect(nx.available?).to be false
    end

    it "returns an error trying to connect to VmHost" do
      expect(sshable).to receive(:connect).and_raise Sshable::SshError.new("ssh failed", "", "", nil, nil)
      expect(nx.available?).to be false
    end
  end

  describe "#clock_source_unhealthy?" do
    it "returns true when the clock source check fails" do
      session = Net::SSH::Connection::Session.allocate
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("hpet acpi_pm \n", 0))
      expect(Clog).to receive(:emit).with("unexpected clock source", Hash).and_call_original
      expect(nx.clock_source_unhealthy?).to be true
    end

    it "returns false when the clock source check passes" do
      session = Net::SSH::Connection::Session.allocate
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:_exec!).with("cat /sys/devices/system/clocksource/clocksource0/available_clocksource").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("tsc hpet acpi_pm \n", 0))
      expect(nx.clock_source_unhealthy?).to be false
    end

    it "returns false when it cannot connect to the host" do
      expect(sshable).to receive(:connect).and_raise Sshable::SshError.new("ssh failed", "", "", nil, nil)
      expect(nx.clock_source_unhealthy?).to be false
    end

    it "raises when it cannot connect to the host and raise_on_error is true" do
      expect(sshable).to receive(:connect).and_raise Sshable::SshError.new("ssh failed", "", "", nil, nil)
      expect { nx.clock_source_unhealthy?(raise_on_error: true) }.to raise_error(Sshable::SshError)
    end
  end

  describe "#check_boot_id" do
    it "does nothing when the boot_id still matches" do
      vm_host.update(last_boot_id: "boot-id")
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.check_boot_id }.not_to hop
    end

    it "does nothing when last_boot_id is unset" do
      vm_host.update(last_boot_id: nil)
      expect(nx).to receive(:get_boot_id).and_return("boot-id")
      expect { nx.check_boot_id }.not_to hop
    end

    it "pages, adopts the new boot_id, and hops to start_slices on a mismatch" do
      vm_host.update(last_boot_id: "oldboot")
      expect(nx).to receive(:get_boot_id).and_return("newboot")
      expect { nx.check_boot_id }.to hop("start_slices")
      expect(vm_host.reload.last_boot_id).to eq("newboot")
      page = Page.first
      expect(page.summary).to eq("Recorded last_boot_id of #{vm_host.ubid} differs from the actual boot_id; treating as an out-of-band reboot and restarting its VMs")
      expect(page.resource_id).to eq(vm_host.id)
    end
  end
end

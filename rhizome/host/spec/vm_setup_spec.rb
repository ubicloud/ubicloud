# frozen_string_literal: true

require_relative "../lib/vm_setup"

RSpec.describe VmSetup do
  mock_vm_path = Class.new(VmPath) do
    attr_reader :writes
    def initialize(vm_name)
      super
      @writes = {}
    end

    def write(path, s)
      s += "\n" unless s.end_with?("\n")
      @writes[File.basename(path)] = s
    end
  end

  subject(:vs) {
    Class.new(described_class) do
      def no_valid_ch_version
        nil
      end

      def no_valid_firmware_version
        nil
      end
    end.new("test")
  }

  it "can halve an IPv6 network" do
    lower, upper = vs.subdivide_network(NetAddr.parse_net("2a01:4f9:2b:35b:7e40::/79"))
    expect(lower.to_s).to eq("2a01:4f9:2b:35b:7e40::/80")
    expect(upper.to_s).to eq("2a01:4f9:2b:35b:7e41::/80")
  end

  it "can enable cpu.max.burst on a slice's cgroup" do
    expect(File).to receive(:write).with("/sys/fs/cgroup/test.slice/test.service/cpu.max.burst", "42000")
    vs.enable_bursting("test.slice", 42)
  end

  describe "#write_user_data" do
    let(:vps) { mock_vm_path.new("test") }

    before { allow(vs).to receive(:vp).and_return(vps) }

    def written_user_data
      vps.writes["user-data"]
    end

    def parse_user_data
      raw = written_user_data
      expect(raw).to start_with("#cloud-config\n")
      YAML.safe_load(raw)
    end

    it "generates valid cloud-config with no swap" do
      vs.write_user_data("some_user", ["some_ssh_key"], nil, "")
      expect(written_user_data).to eq <<~'YAML'
        #cloud-config
        users:
        - name: some_user
          sudo: ALL=(ALL) NOPASSWD:ALL
          shell: "/bin/bash"
          ssh_authorized_keys:
          - some_ssh_key
        ssh_pwauth: false
        ssh_genkeytypes:
        - ed25519
        ssh_quiet_keygen: true
        runcmd:
        - systemctl daemon-reload
        bootcmd:
        - nft add table ip6 filter
        - nft add chain ip6 filter output \{ type filter hook output priority 0 \; \}
        - nft add rule ip6 filter output ip6 daddr fd00:0b1c:100d:5AFE::/64 meta skuid \!\= 0 tcp flags syn reject with tcp reset
      YAML
    end

    it "generates valid cloud-config with swap" do
      vs.write_user_data("some_user", ["some_ssh_key"], 123, "")
      config = parse_user_data
      expect(config["swap"]).to eq({"filename" => "/swapfile", "size" => 123})
      expect(written_user_data).to include("swap:\n  filename: \"/swapfile\"\n  size: 123\n")
    end

    it "fails if the swap is not an integer" do
      expect {
        vs.write_user_data("some_user", ["some_ssh_key"], "123", "")
      }.to raise_error RuntimeError, "BUG: swap_size_bytes must be an integer"
    end

    it "includes install commands and nft setup in runcmd for debian boot images" do
      vs.write_user_data("user", ["key"], nil, "debian-12")
      config = parse_user_data
      expect(config["runcmd"]).to include("apt-get update")
      expect(config["runcmd"]).to include("apt-get install -y nftables")
      expect(config["runcmd"]).to include("nft add table ip6 filter")
    end

    it "includes install commands and nft setup in runcmd for almalinux boot images" do
      vs.write_user_data("user", ["key"], nil, "almalinux-9")
      config = parse_user_data
      expect(config["runcmd"]).to include("dnf install -y nftables")
      expect(config["runcmd"]).to include("nft add table ip6 filter")
    end

    it "includes no install commands for ubuntu boot images" do
      vs.write_user_data("user", ["key"], nil, "ubuntu-noble")
      config = parse_user_data
      expect(config["runcmd"]).to eq(["systemctl daemon-reload"])
    end

    it "guards bootcmd's nft rules so they're skipped, not errored, before nftables is installed on almalinux" do
      vs.write_user_data("user", ["key"], nil, "almalinux-9")
      config = parse_user_data
      expect(config["bootcmd"].first).to eq("command -v nft > /dev/null && nft add table ip6 filter")
    end

    it "guards bootcmd's nft rules so they're skipped, not errored, before nftables is installed on debian" do
      vs.write_user_data("user", ["key"], nil, "debian-12")
      config = parse_user_data
      expect(config["bootcmd"].first).to eq("command -v nft > /dev/null && nft add table ip6 filter")
    end

    it "does not guard bootcmd's nft rules on ubuntu, which ships nftables by default" do
      vs.write_user_data("user", ["key"], nil, "ubuntu-noble")
      config = parse_user_data
      expect(config["bootcmd"].first).to eq("nft add table ip6 filter")
    end

    it "includes init_script as a string in runcmd" do
      vs.write_user_data("user", ["key"], nil, "", init_script: "#!/bin/bash\necho hello")
      config = parse_user_data
      expect(config["runcmd"].last).to eq("#!/bin/bash\necho hello")
    end

    it "safely handles YAML-special usernames" do
      vs.write_user_data("NO", ["key"], nil, "")
      config = parse_user_data
      expect(config["users"].first["name"]).to eq("NO")
    end

    it "handles multiple SSH keys" do
      keys = ["ssh-ed25519 AAAAC3Nz... user@host", "ssh-rsa AAAAB3Nz... other@host"]
      vs.write_user_data("user", keys, nil, "")
      config = parse_user_data
      expect(config["users"].first["ssh_authorized_keys"]).to eq(keys)
    end

    it "handles empty public keys" do
      vs.write_user_data("user", [], nil, "")
      config = parse_user_data
      expect(config["users"].first["ssh_authorized_keys"]).to eq([])
    end

    %w[yes no true false null ~].freeze.each do |special_name|
      it "preserves YAML-special username #{special_name.inspect} as a string" do
        vs.write_user_data(special_name, ["key"], nil, "")
        config = parse_user_data
        expect(config["users"].first["name"]).to eq(special_name)
        expect(config["users"].first["name"]).to be_a(String)
      end
    end

    it "preserves SSH key with spaces in comment" do
      key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ John Doe's key"
      vs.write_user_data("user", [key], nil, "")
      config = parse_user_data
      expect(config["users"].first["ssh_authorized_keys"]).to eq([key])
    end

    it "preserves SSH key with no comment" do
      key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKtestkeywithnocomment"
      vs.write_user_data("user", [key], nil, "")
      config = parse_user_data
      expect(config["users"].first["ssh_authorized_keys"]).to eq([key])
    end

    it "does not line-wrap a long RSA 4096 key" do
      long_key = "ssh-rsa " + "A" * 700 + " user@host"
      vs.write_user_data("user", [long_key], nil, "")
      expect(written_user_data).to include(long_key)
      config = parse_user_data
      expect(config["users"].first["ssh_authorized_keys"]).to eq([long_key])
    end

    it "preserves init script with YAML special characters" do
      script = "key: value\n- list item\n# comment line"
      vs.write_user_data("user", ["key"], nil, "", init_script: script)
      config = parse_user_data
      expect(config["runcmd"].last).to eq(script)
    end

    it "preserves init script with shell metacharacters" do
      script = "echo 'hello \"world\"' && exit 0"
      vs.write_user_data("user", ["key"], nil, "", init_script: script)
      config = parse_user_data
      expect(config["runcmd"].last).to eq(script)
    end

    it "preserves multi-line init script as a single string" do
      script = "#!/bin/bash\nset -euo pipefail\necho hello\nexit 0"
      vs.write_user_data("user", ["key"], nil, "", init_script: script)
      config = parse_user_data
      expect(config["runcmd"].last).to eq(script)
      expect(config["runcmd"].last).to be_a(String)
    end

    it "stores swap size as an integer, not a string" do
      vs.write_user_data("user", ["key"], 1073741824, "")
      config = parse_user_data
      expect(config["swap"]["size"]).to eq(1073741824)
      expect(config["swap"]["size"]).to be_a(Integer)
    end
  end

  describe "#cloudinit" do
    let(:vps) { mock_vm_path.new("test") }
    let(:nics) { [VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest", "3e:bd:a5:96:f7:b9", "10.0.0.254/32")] }

    before do
      allow(vs).to receive(:vp).and_return(vps)
      allow(vs).to receive(:write_user_data)
      expect(vs).to receive(:_run_command).with("mkdosfs", "-n", "CIDATA", "-C", "/vm/test/cloudinit.img", "128")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/user-data", "::")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/meta-data", "::")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/network-config", "::")
      allow(vs).to receive(:rm_if_exists)
      allow(FileUtils).to receive(:chmod)
      allow(FileUtils).to receive(:chown)
    end

    it "generates valid YAML meta-data with instance-id and local-hostname" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      expect(vps.writes["meta-data"]).to eq <<~YAML
        ---
        instance-id: test
        local-hostname: test
      YAML
    end

    it "generates valid YAML network-config with ethernets" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      expect(vps.writes["network-config"]).to eq <<~YAML
        ---
        version: 2
        ethernets:
          enx3ebda596f7b9:
            match:
              macaddress: "3e:bd:a5:96:f7:b9"
            dhcp6: true
            dhcp4: true
      YAML
    end

    it "quotes MAC addresses that YAML 1.1 would parse as sexagesimal" do
      sexagesimal_nics = [VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest", "12:40:37:27:57:41", "10.0.0.254/32")]
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", sexagesimal_nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      raw_yaml = vps.writes["network-config"]
      expect(raw_yaml).to include('macaddress: "12:40:37:27:57:41"')
      config = YAML.safe_load(raw_yaml)
      expect(config["ethernets"]["enx124037275741"]["match"]["macaddress"]).to eq("12:40:37:27:57:41")
      expect(config["ethernets"]["enx124037275741"]["match"]["macaddress"]).to be_a(String)
    end

    it "generates network-config with multiple NICs" do
      multi_nics = [
        VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest1", "3e:bd:a5:96:f7:b9", "10.0.0.254/32"),
        VmSetup::Nic.new("fddf:53d2:4c89:2305:46a0::/79", "10.10.10.10/32", "nctest2", "fb:55:dd:ba:21:0a", "10.0.0.253/32"),
      ]
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", multi_nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      config = YAML.safe_load(vps.writes["network-config"])
      expect(config["ethernets"].keys).to contain_exactly("enx3ebda596f7b9", "enxfb55ddba210a")
    end

    it "uses nth(1) for DHCP range when nic net4 is not /32" do
      non_slash32_nics = [VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.1.0/24", "nctest", "3e:bd:a5:96:f7:b9", "10.0.0.254/32")]
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", non_slash32_nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("dhcp-range=nctest,192.168.1.1,192.168.1.1,6h")
    end

    it "binds a dhcp-host entry for each NIC, ignoring the client identifier" do
      multi_nics = [
        VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest1", "3e:bd:a5:96:f7:b9", "10.0.0.254/32"),
        VmSetup::Nic.new("fddf:53d2:4c89:2305:46a0::/79", "10.10.10.10/32", "nctest2", "fb:55:dd:ba:21:0a", "10.0.0.253/32"),
      ]
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", multi_nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("dhcp-host=3e:bd:a5:96:f7:b9,id:*,192.168.5.50")
      expect(dnsmasq_conf).to include("dhcp-host=fb:55:dd:ba:21:0a,id:*,10.10.10.10")
    end

    it "queries one upstream per family when the VM has a public IPv4" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false, ip4: "123.123.123.123/32")
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("all-servers\nserver=8.8.8.8\nserver=2606:4700:4700::1111\nserver=/github.com/8.8.8.8\nserver=/github.com/2001:4860:4860::8888\ndhcp-option")
      expect(dnsmasq_conf).not_to include("strict-order")
      expect(dnsmasq_conf).not_to include("server=2001:4860:4860::8888")
      expect(dnsmasq_conf).not_to include("server=1.1.1.1")
    end

    it "queries two IPv6 upstreams when the VM has no public IPv4" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false, ip4: "")
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("all-servers\nserver=2001:4860:4860::8888\nserver=2606:4700:4700::1111\nserver=/github.com/2001:4860:4860::8888\ndhcp-option")
      expect(dnsmasq_conf).not_to include("server=8.8.8.8")
    end

    it "queries two IPv6 upstreams when the ip4 kwarg is omitted" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("all-servers\nserver=2001:4860:4860::8888\nserver=2606:4700:4700::1111\nserver=/github.com/2001:4860:4860::8888\ndhcp-option")
      expect(dnsmasq_conf).not_to include("server=8.8.8.8")
    end
  end

  describe "#purge" do
    it "can purge" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test")
      expect(FileUtils).to receive(:rm_r).with("/etc/systemd/system/test.service")
      expect(FileUtils).to receive(:rm_r).with("/etc/systemd/system/test.service.d")
      expect(FileUtils).to receive(:rm_r).with("/etc/systemd/system/test-dnsmasq.service")
      expect(FileUtils).to receive(:rm_r).with("/etc/systemd/system/test-metrics.service")
      expect(FileUtils).to receive(:rm_r).with("/etc/systemd/system/test-vcpu-pin.service")
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(FileUtils).to receive(:rm_r).with("/var/lib/runner-metrics/test.raw")
      expect(vs).to receive(:purge_storage)
      expect(vs).to receive(:purge_prep_stdin)
      expect(vs).to receive(:unmount_hugepages)
      expect(vs).to receive(:_run_command).with("deluser", "--remove-home", "test")
      expect(FileUtils).to receive(:rm_r).with("/vm/test")
      home_parent = instance_double(File)
      expect(File).to receive(:open).with("/vm").and_yield(home_parent)
      expect(home_parent).to receive(:fsync)
      expect(vs).to receive(:block_ip4)

      vs.purge
    end
  end

  describe "#unmount_hugepages" do
    it "returns early when hugepages is disabled" do
      vs.instance_variable_set(:@hugepages, false)
      expect(vs).not_to receive(:_run_command)
      vs.unmount_hugepages
    end

    it "can unmount hugepages" do
      expect(vs).to receive(:_run_command).with("umount", "/vm/test/hugepages")
      vs.unmount_hugepages
    end

    it "exits silently if hugepages isn't mounted" do
      expect(vs).to receive(:_run_command).with("umount", "/vm/test/hugepages").and_raise(CommandFail.new("", "", "/vm/test/hugepages: no mount point specified."))
      vs.unmount_hugepages
    end

    it "fails if umount fails with an unexpected error" do
      expect(vs).to receive(:_run_command).with("umount", "/vm/test/hugepages").and_raise(CommandFail.new("", "", "/vm/test/hugepages: wait, what?"))
      expect { vs.unmount_hugepages }.to raise_error CommandFail
    end
  end

  describe "#recreate_unpersisted" do
    it "can recreate unpersisted state" do
      expect(vs).to receive(:setup_networking).with(true, "gua", "ip4", "local_ip4", "nics", false, "10.0.0.2", multiqueue: true)
      expect(vs).to receive(:hugepages).with(4)
      expect(vs).to receive(:storage).with("storage_params", "storage_secrets", false)
      expect(vs).to receive(:prepare_gpus).with([], nil)
      expect(vs).to receive(:allow_iommufd).with([])
      expect(vs).to receive(:start_systemd_unit)
      expect(vs).to receive(:enable_bursting).with("some_slice.slice", 200)
      expect(vs).to receive(:update_via_routes)

      vs.recreate_unpersisted(
        "gua", "ip4", "local_ip4", "nics", 4, false, "storage_params", "storage_secrets",
        "10.0.0.2", [], "some_slice.slice", 200, nil, multiqueue: true,
      )
    end

    it "can create unpersisted state without bursting" do
      expect(vs).to receive(:setup_networking).with(true, "gua", "ip4", "local_ip4", "nics", false, "10.0.0.2", multiqueue: true)
      expect(vs).to receive(:hugepages).with(4)
      expect(vs).to receive(:storage).with("storage_params", "storage_secrets", false)
      expect(vs).to receive(:prepare_gpus).with(["dev"], 1).ordered
      expect(vs).to receive(:allow_iommufd).with(["dev"]).ordered
      expect(vs).to receive(:start_systemd_unit).ordered
      expect(vs).to receive(:update_via_routes)

      vs.recreate_unpersisted(
        "gua", "ip4", "local_ip4", "nics", 4, false, "storage_params", "storage_secrets",
        "10.0.0.2", ["dev"], "system.slice", 0, 1, multiqueue: true,
      )
    end
  end

  describe "#install_systemd_unit" do
    let(:storage_params) {
      [
        {"disk_index" => 0, "device_id" => "vol_0", "encrypted" => true, "vhost_block_backend_version" => "v0.4.0"},
        {"disk_index" => 1, "device_id" => "vol_1", "encrypted" => false, "read_only" => true, "image" => "some-ai-model", "vhost_block_backend_version" => "v0.4.0"},
        {"disk_index" => 2, "device_id" => "vol_2", "encrypted" => true, "read_only" => false, "vhost_block_backend_version" => "v0.4.0"},
      ]
    }
    let(:args) { [2, "1:1:1:2", 2, storage_params, [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")], [], "system.slice", 0, "ubuntu-noble"] }

    it "uses cloud-hypervisor by default" do
      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      expect(vs).to receive(:build_ch_service).and_return("CH_SERVICE")
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")

      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service).with("CH_SERVICE")
    end

    it "uses QEMU when requested" do
      vs.instance_variable_set(:@hypervisor, "qemu")

      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      expect(vs).to receive(:build_qemu_service).and_return("QEMU_SERVICE")
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")

      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service).with("QEMU_SERVICE")
    end

    it "can write a cloud-hypervisor systemd unit" do
      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("35.1", "sha256_ch_bin", "sha256_ch_remote"))

      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("[Service]")
        expect(content).to include("Slice=system.slice")
        expect(content).to include("NetworkNamespacePath=/var/run/netns/test")
        expect(content).not_to include("StandardOutput=")

        expect(content).to include("ExecStart=/opt/cloud-hypervisor/v35.1/cloud-hypervisor -v")
        %w[
          --api-socket path=/tmp/ch.sock \
          --kernel /opt/fw/CLOUDHV-202311.fd \
          --disk path=/vm/test/cloudinit.img \
          --console off --serial file=/vm/test/serial.log \
          --cpus boot=2,topology=1:1:1:2 \
          --memory size=2G,hugepages=on,hugepage_size=1G \
          --net mac=02:aa:bb:cc:dd:01,tap=tap0,ip=,mask=,num_queues=5
        ].freeze.each { |frag| expect(content).to include(frag) }

        expect(content).to include("Restart=no")
        expect(content).to include("User=test")
        expect(content).to include("Group=test")
        expect(content).to include("LimitNOFILE=500000")
        expect(content).to include("After=test-0-storage.service")
        expect(content).to include("Requires=test-0-storage.service")
        expect(content).not_to include("After=test-1-storage.service")
        expect(content).not_to include("Requires=test-1-storage.service")
        expect(content).to include("After=test-2-storage.service")
        expect(content).to include("Requires=test-2-storage.service")
      }
    end

    it "appends serial output when append_serial_console is set" do
      stub_const("CloudHypervisor::Version::INSTALLED", CloudHypervisor::Version::SUPPORTED)
      stub_const("CloudHypervisor::Firmware::INSTALLED", CloudHypervisor::Firmware::SUPPORTED)
      vs = described_class.new("test",
        ch_version: CloudHypervisor::Version::SUPPORTED.keys.first,
        firmware_version: CloudHypervisor::Firmware::SUPPORTED.keys.first,
        append_serial_console: true)

      expect(File).to receive(:write).with(vs.vp.dnsmasq_service, anything)
      expect(File).to receive(:write).with(
        vs.vp.systemd_service,
        a_string_including(
          "--console off --serial tty",
          "StandardOutput=append:/vm/test/serial.log",
          "StandardError=journal",
        ),
      )
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")

      vs.install_systemd_unit(*args)
    end

    it "disables net offload for almalinux-10, which drops DHCPv6 replies otherwise" do
      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("35.1", "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, *args[...-1], "almalinux-10")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("--net mac=02:aa:bb:cc:dd:01,tap=tap0,ip=,mask=,num_queues=5,offload_tso=off,offload_ufo=off,offload_csum=off")
      }
    end

    it "can write a QEMU systemd unit" do
      vs.instance_variable_set(:@hypervisor, "qemu")

      vps = instance_spy(VmPath,
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img",
        qmp_sock: "/vm/test/qmp.sock")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:cpu_vendor).and_return("GenuineIntel")
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("[Service]")
        expect(content).to include("Slice=system.slice")
        expect(content).to include("NetworkNamespacePath=/var/run/netns/test")

        expect(content).to include("ExecStart=qemu-system-#{Arch.render(x64: "x86_64", arm64: "aarch64")}")
        %w[
          -bios /opt/fw/QEMU.fd
          -object memory-backend-memfd,id=mem0,size=2G,hugetlb=on,hugetlbsize=1G,prealloc=on,share=on
          -numa node,memdev=mem0
          -m 2G
          -smp cpus=2,maxcpus=2,threads=1,cores=1,dies=1,sockets=2
          -cpu host
          -enable-kvm
          -machine accel=kvm,type=q35
          -drive if=none,file=/vm/test/cloudinit.img,format=raw,readonly=on,id=cidrive
          -device virtio-blk-pci,drive=cidrive,romfile=
          -netdev tap,id=net0,ifname=tap0,script=no,downscript=no,queues=2,vhost=on
          -device virtio-net-pci,mac=02:aa:bb:cc:dd:01,netdev=net0,mq=on,romfile=
          -serial file:/vm/test/serial.log
          -display none
          -vga none
          -qmp unix:/vm/test/qmp.sock,server=on,wait=off
        ].freeze.each { |frag| expect(content).to include(frag) }

        expect(content).to include("KillSignal=SIGTERM")
        expect(content).to include("TimeoutStopSec=30s")
        expect(content).to include("Restart=no")
        expect(content).to include("User=test")
        expect(content).to include("Group=test")
        expect(content).to include("LimitNOFILE=500000")
      }
    end

    it "raises BUG when cpu_topology contains special characters" do
      expect { vs.send(:install_systemd_unit, 2, '"1:1:1:2"', 2, [], [], [], "system.slice", 0, "ubuntu-noble") }.to raise_error("BUG")
    end

    it "limits the queue pairs of a QEMU VM's tap device to 256" do
      vs.instance_variable_set(:@hypervisor, "qemu")

      vps = instance_spy(VmPath,
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:cpu_vendor).and_return("GenuineIntel")

      vs.send(:install_systemd_unit, 384, "2:96:1:2", *args[2..])

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("-smp cpus=384,maxcpus=384,threads=2,cores=96,dies=1,sockets=2")
        expect(content).to include("-netdev tap,id=net0,ifname=tap0,script=no,downscript=no,queues=256,vhost=on")
      }
    end

    it "adds topoext when CPU vendor is AMD" do
      vs.instance_variable_set(:@hypervisor, "qemu")

      vps = instance_spy(VmPath,
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:cpu_vendor).and_return("AuthenticAMD")

      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("-cpu host,topoext=on")
        expect(content).not_to include("-cpu host\n")
      }
    end
  end

  describe "#restart" do
    it "can restart a VM" do
      expect(vs).to receive(:restart_systemd_unit)
      expect(vs).to receive(:enable_bursting).with("some_slice.slice", 50)

      vs.restart("some_slice.slice", 50)
    end

    it "skips enable_bursting when cpu_burst_percent_limit is 0" do
      expect(vs).to receive(:restart_systemd_unit)
      expect(vs).not_to receive(:enable_bursting)

      vs.restart("some_slice.slice", 0)
    end
  end

  describe "#storage" do
    let(:storage_params) {
      [
        {"boot" => true, "size_gib" => 20, "device_id" => "test_0", "disk_index" => 0, "encrypted" => false},
        {"boot" => false, "size_gib" => 20, "device_id" => "test_1", "disk_index" => 1, "encrypted" => true},
        {"boot" => false, "size_gib" => 0, "device_id" => "test_2", "disk_index" => 0, "encrypted" => false, "read_only" => true},
      ]
    }
    let(:storage_secrets) {
      {
        "test_1" => "storage_secrets",
      }
    }
    let(:storage_volumes) {
      v1 = instance_double(StorageVolume)
      v2 = instance_double(StorageVolume)
      allow(v1).to receive_messages(vhost_sock: "/var/storage/vhost/vhost.1")
      allow(v2).to receive_messages(vhost_sock: "/var/storage/vhost/vhost.2")
      [v1, v2]
    }

    before do
      expect(StorageVolume).to receive(:new).with("test", storage_params[0]).and_return(storage_volumes[0])
      expect(StorageVolume).to receive(:new).with("test", storage_params[1]).and_return(storage_volumes[1])
    end

    it "can setup storage (prep)" do
      expect(storage_volumes[0]).to receive(:start).with(nil)
      expect(storage_volumes[0]).to receive(:prep).with(nil)
      expect(storage_volumes[1]).to receive(:start).with(storage_secrets["test_1"])
      expect(storage_volumes[1]).to receive(:prep).with(storage_secrets["test_1"])

      vs.storage(storage_params, storage_secrets, true)
    end

    it "can setup storage (no prep)" do
      expect(storage_volumes[0]).to receive(:start).with(nil)
      expect(storage_volumes[1]).to receive(:start).with(storage_secrets["test_1"])

      vs.storage(storage_params, storage_secrets, false)
    end
  end

  describe "#apply_storage_io_limits" do
    it "reapplies limits only for volumes that were boosted for warm-up" do
      boosted = {"disk_index" => 0, "device_id" => "d0", "vhost_block_backend_version" => "v0.1", "encrypted" => true, "max_read_mbytes_per_sec" => 50, "boost_io_until_caught_up" => true}
      plain = {"disk_index" => 1, "device_id" => "d1", "vhost_block_backend_version" => "v0.1", "encrypted" => true, "max_read_mbytes_per_sec" => 50}
      expect(File).to receive(:stat).with("/var/storage/test/0").and_return(instance_double(File::Stat, dev_major: 259, dev_minor: 1))
      expect(Dir).to receive(:[]).with("/dev/disk/by-id/*").and_return(["/dev/disk/by-id/nvme-eui.01"])
      expect(File).to receive(:realpath).with("/dev/disk/by-id/nvme-eui.01").and_return("/dev/nvme0n1p1")
      expect(File).to receive(:stat).with("/dev/nvme0n1p1").and_return(instance_double(File::Stat, rdev_major: 259, rdev_minor: 1))
      expect_any_instance_of(StorageVolume).to receive(:_run_command).with("systemctl", "set-property", "test-0-storage.service",
        "IOReadBandwidthMax=/dev/disk/by-id/nvme-eui.01 52428800")

      vs.apply_storage_io_limits([boosted, plain])
    end
  end

  describe "#setup_networking" do
    it "can setup networking" do
      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      gua = "fddf:53d2:4c89:2305:46a0::"
      guest_ephemeral = NetAddr.parse_net("fddf:53d2:4c89:2305::/65")
      clover_ephemeral = NetAddr.parse_net("fddf:53d2:4c89:2305:8000::/65")
      ip4 = "192.168.1.100"

      expect(vs).to receive(:unblock_ip4).with("192.168.1.100")
      expect(vs).to receive(:interfaces).with([], true)
      expect(vs).to receive(:setup_veths_6) {
        expect(_1.to_s).to eq(guest_ephemeral.to_s)
        expect(_2.to_s).to eq(clover_ephemeral.to_s)
        expect(_3).to eq(gua)
        expect(_4).to be(false)
      }
      expect(vs).to receive(:setup_taps_6).with(gua, [], "10.0.0.2")
      expect(vs).to receive(:routes4).with(ip4, "local_ip4", [])
      expect(vs).to receive(:write_nftables_conf).with(ip4, "local_ip4", gua, [])
      expect(vs).to receive(:forwarding)

      expect(vps).to receive(:write_guest_ephemeral).with(guest_ephemeral.to_s)
      expect(vps).to receive(:write_clover_ephemeral).with(clover_ephemeral.to_s)

      vs.setup_networking(false, gua, ip4, "local_ip4", [], false, "10.0.0.2", multiqueue: true)
    end

    it "can setup networking for empty ip4" do
      gua = "fddf:53d2:4c89:2305:46a0::"
      expect(vs).to receive(:interfaces).with([], false)
      expect(vs).to receive(:setup_veths_6)
      expect(vs).to receive(:setup_taps_6).with(gua, [], "10.0.0.2")
      expect(vs).to receive(:routes4).with(nil, "local_ip4", [])
      expect(vs).to receive(:forwarding)
      expect(vs).to receive(:write_nftables_conf)

      vs.setup_networking(true, gua, "", "local_ip4", [], false, "10.0.0.2", multiqueue: false)
    end

    it "writes ephemeral addresses when not skip_persisted and ip4 is empty" do
      vps = mock_vm_path.new("test")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      gua = "fddf:53d2:4c89:2305:46a0::"

      expect(vs).to receive(:interfaces).with([], false)
      expect(vs).to receive(:setup_veths_6)
      expect(vs).to receive(:setup_taps_6).with(gua, [], "10.0.0.2")
      expect(vs).to receive(:routes4).with(nil, "local_ip4", [])
      expect(vs).to receive(:forwarding)
      expect(vs).to receive(:write_nftables_conf)

      vs.setup_networking(false, gua, "", "local_ip4", [], false, "10.0.0.2", multiqueue: false)

      expect(vps.writes["guest_ephemeral"]).to eq("fddf:53d2:4c89:2305::/65\n")
      expect(vps.writes["clover_ephemeral"]).to eq("fddf:53d2:4c89:2305:8000::/65\n")
    end

    it "skips unblock_ip4 when not skip_persisted but ip4 is empty" do
      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      gua = "fddf:53d2:4c89:2305:46a0::"

      expect(vs).not_to receive(:unblock_ip4)
      expect(vs).to receive(:interfaces).with([], false)
      expect(vs).to receive(:setup_veths_6)
      expect(vs).to receive(:setup_taps_6).with(gua, [], "10.0.0.2")
      expect(vs).to receive(:routes4).with(nil, "local_ip4", [])
      expect(vs).to receive(:forwarding)
      expect(vs).to receive(:write_nftables_conf)

      vs.setup_networking(false, gua, "", "local_ip4", [], false, "10.0.0.2", multiqueue: false)
    end

    it "can generate nftables config" do
      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      gua = "fddf:53d2:4c89:2305:46a0::/79"
      ip4 = "123.123.123.123"
      nics = [
        %w[fd48:666c:a296:ce4b:2cc6::/79 192.168.5.50/32 ncaka58xyg 3e:bd:a5:96:f7:b9].freeze,
        %w[fddf:53d2:4c89:2305:46a0::/79 10.10.10.10/32 ncbbbbbbbb fb:55:dd:ba:21:0a].freeze,
      ].map { VmSetup::Nic.new(*_1) }

      expect(vps).to receive(:write_nftables_conf).with(<<NFTABLES_CONF)
table ip raw {
  chain prerouting {
    type filter hook prerouting priority raw; policy accept;
    # allow dhcp
    udp sport 68 udp dport 67 accept
    udp sport 67 udp dport 68 accept

    # avoid ip4 spoofing
    ether saddr {3e:bd:a5:96:f7:b9, fb:55:dd:ba:21:0a} ip saddr != {192.168.5.50/32, 10.10.10.10/32, 123.123.123.123} drop
  }
  chain postrouting {
    type filter hook postrouting priority raw; policy accept;
    # avoid dhcp ports to be used for spoofing
    oifname vethitest udp sport { 67, 68 } udp dport { 67, 68 } drop
  }
}
table ip6 raw {
  chain prerouting {
    type filter hook prerouting priority raw; policy accept;
    # avoid ip6 spoofing
    ether saddr 3e:bd:a5:96:f7:b9 ip6 saddr != {fddf:53d2:4c89:2305:46a0::/80,fd48:666c:a296:ce4b:2cc6::/79,fe80::3cbd:a5ff:fe96:f7b9} drop
    ether saddr fb:55:dd:ba:21:0a ip6 saddr != fddf:53d2:4c89:2305:46a0::/79 drop
  }
}

table ip6 nat_metadata_endpoint {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    ip6 daddr FD00:0B1C:100D:5AFE:CE:: tcp dport 80 dnat to [FD00:0B1C:100D:5AFE:CE::]:8080
  }
}

# NAT4 rules
table ip nat {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    ip daddr 123.123.123.123 dnat to 192.168.5.50
  }

  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr 192.168.5.50 ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to 123.123.123.123
    ip saddr 192.168.5.50 ip daddr 192.168.5.50 snat to 123.123.123.123
    ip saddr 169.254.0.11 udp dport 53 snat to 123.123.123.123
    ip saddr 169.254.0.11 tcp dport 53 snat to 123.123.123.123
  }
}

table inet fw_table {
  chain forward_ingress {
    type filter hook forward priority filter; policy drop;
    ip saddr 0.0.0.0/0 tcp dport 22 ip daddr 192.168.5.50/32 ct state established,related,new counter accept
    ip saddr 192.168.5.50/32 tcp sport 22 ct state established,related counter accept
  }
}
NFTABLES_CONF
      expect(vs).to receive(:apply_nftables)
      vs.write_nftables_conf(ip4, "169.254.0.10/32", gua, nics)
    end
  end

  describe "#hugepages" do
    it "returns early when hugepages is disabled" do
      vs.instance_variable_set(:@hugepages, false)
      expect(FileUtils).not_to receive(:mkdir_p)
      vs.hugepages(2)
    end

    it "can setup hugepages" do
      expect(vs).to receive(:_run_command).with("mountpoint", "-q", "/vm/test/hugepages").and_raise(CommandFail.new("", "", ""))
      expect(FileUtils).to receive(:mkdir_p).with("/vm/test/hugepages")
      expect(FileUtils).to receive(:chown).with("test", "test", "/vm/test/hugepages")
      expect(vs).to receive(:_run_command).with("mount", "-t", "hugetlbfs", "-o", "uid=test,size=2G", "nodev", "/vm/test/hugepages")
      vs.hugepages(2)
    end

    it "doesn't mount hugepages again if already mounted" do
      expect(vs).to receive(:_run_command).with("mountpoint", "-q", "/vm/test/hugepages")
      expect(FileUtils).not_to receive(:mkdir_p)
      vs.hugepages(2)
    end
  end

  describe "#start_systemd_unit" do
    it "can start systemd unit" do
      expect(vs).to receive(:_run_command).with("systemctl", "start", "test")
      vs.start_systemd_unit
    end
  end

  describe "#restart_systemd_unit" do
    it "can restart systemd unit" do
      expect(vs).to receive(:_run_command).with("systemctl", "restart", "test")
      vs.restart_systemd_unit
    end
  end

  describe "#unblock_ip4" do
    it "can unblock ip4" do
      f = instance_double(File)
      expect(File).to receive(:open) do |path, *_args|
        expect(path).to eq("/etc/nftables.d/test.conf.tmp")
      end.and_yield(f)

      expect(f).to receive(:flock).with(File::LOCK_EX | File::LOCK_NB)
      expect(f).to receive(:puts).with(<<NFTABLES_CONF)
#!/usr/sbin/nft -f
add element inet drop_unused_ip_packets allowed_ipv4_addresses { 1.1.1.1 }
NFTABLES_CONF
      expect(File).to receive(:rename).with("/etc/nftables.d/test.conf.tmp", "/etc/nftables.d/test.conf")

      expect(vs).to receive(:_run_command).with("systemctl reload nftables")

      vs.unblock_ip4("1.1.1.1/32")
    end
  end

  describe "#block_ip4" do
    it "can block ip4" do
      expect(vs).to receive(:rm_if_exists).with("/etc/nftables.d/test.conf")
      expect(vs).to receive(:_run_command).with("systemctl reload nftables")

      vs.block_ip4
    end
  end

  describe "#purge_network" do
    it "ignores 'no such file or directory' error when deleting netns" do
      expect(vs).to receive(:block_ip4)
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test").and_raise(
        CommandFail.new("err", "", 'Cannot remove namespace file "/var/run/netns/test": No such file or directory'),
      )
      expect { vs.purge_network }.not_to raise_error
    end

    it "re-raises unexpected errors when deleting netns" do
      expect(vs).to receive(:block_ip4)
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test").and_raise(
        CommandFail.new("err", "", "some unexpected error"),
      )
      expect { vs.purge_network }.to raise_error(CommandFail)
    end
  end

  describe "#purge_without_network" do
    it "removes service files, reloads daemon, purges storage and hugepages" do
      expect(vs).to receive(:rm_if_exists).with("/etc/systemd/system/test.service")
      expect(vs).to receive(:rm_if_exists).with("/etc/systemd/system/test.service.d")
      expect(vs).to receive(:rm_if_exists).with("/etc/systemd/system/test-dnsmasq.service")
      expect(vs).to receive(:rm_if_exists).with("/etc/systemd/system/test-metrics.service")
      expect(vs).to receive(:rm_if_exists).with("/etc/systemd/system/test-vcpu-pin.service")
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:rm_if_exists).with("/var/lib/runner-metrics/test.raw")
      expect(vs).to receive(:purge_storage)
      expect(vs).to receive(:purge_prep_stdin)
      expect(vs).to receive(:unmount_hugepages)
      vs.purge_without_network
    end
  end

  describe "#purge_prep_stdin" do
    it "removes every copy of the prep unit's stdin" do
      expect(vs).to receive(:rm_if_exists).with("/dev/shm/prep_test.stdin")
      expect(vs).to receive(:rm_if_exists).with("/dev/shm/prep_test.stdin.tmp")
      expect(vs).to receive(:rm_if_exists).with("/home/rhizome/var/proc/prep_test.stdin")
      expect(vs).to receive(:rm_if_exists).with("/home/rhizome/var/proc/prep_test.stdin.tmp")
      vs.purge_prep_stdin
    end
  end

  describe "#purge_user" do
    it "removes what deluser leaves in the home directory" do
      expect(vs).to receive(:_run_command).with("deluser", "--remove-home", "test")
      expect(FileUtils).to receive(:rm_r).with("/vm/test")
      home_parent = instance_double(File)
      expect(File).to receive(:open).with("/vm").and_yield(home_parent)
      expect(home_parent).to receive(:fsync)
      vs.purge_user
    end

    it "silently ignores 'user does not exist' error, and removes the home directory" do
      expect(vs).to receive(:_run_command).with("deluser", "--remove-home", "test").and_raise(
        CommandFail.new("err", "", "The user `test' does not exist."),
      )
      expect(FileUtils).to receive(:rm_r).with("/vm/test")
      home_parent = instance_double(File)
      expect(File).to receive(:open).with("/vm").and_yield(home_parent)
      expect(home_parent).to receive(:fsync)
      expect { vs.purge_user }.not_to raise_error
    end

    it "re-raises unexpected deluser errors" do
      expect(vs).to receive(:_run_command).with("deluser", "--remove-home", "test").and_raise(
        CommandFail.new("err", "", "some unexpected error"),
      )
      expect { vs.purge_user }.to raise_error(CommandFail)
    end
  end

  describe "#purge_storage" do
    let(:vol_1_params) {
      {
        "size_gib" => 20,
        "device_id" => "test_0",
        "disk_index" => 0,
        "encrypted" => false,
        "vhost_block_backend_version" => "v0.4.0",
      }
    }
    let(:vol_2_params) {
      {
        "size_gib" => 20,
        "device_id" => "test_1",
        "disk_index" => 1,
        "encrypted" => true,
        "vhost_block_backend_version" => "v0.4.0",
      }
    }
    let(:vol_3_params) {
      {
        "size_gib" => 0,
        "device_id" => "test_2",
        "disk_index" => 2,
        "encrypted" => false,
        "read_only" => true,
      }
    }
    let(:params) {
      JSON.generate({storage_volumes: [vol_1_params, vol_2_params, vol_3_params]})
    }

    it "can purge storage" do
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(params)

      # delete the unencrypted volume
      sv_1 = instance_double(StorageVolume)
      expect(StorageVolume).to receive(:new).with("test", vol_1_params).and_return(sv_1)
      expect(sv_1).to receive(:purge_vhost_backend)
      expect(sv_1).to receive(:storage_root).and_return("/var/storage/test")

      # delete the encrypted volume
      sv_2 = instance_double(StorageVolume)
      expect(StorageVolume).to receive(:new).with("test", vol_2_params).and_return(sv_2)
      expect(sv_2).to receive(:purge_vhost_backend)
      expect(sv_2).to receive(:storage_root).and_return("/var/storage/test")
      expect(FileUtils).to receive(:rm_r).with("/var/storage/test").twice
      storage_parent = instance_double(File)
      expect(File).to receive(:open).with("/var/storage").twice.and_yield(storage_parent)
      expect(storage_parent).to receive(:fsync).twice

      vs.purge_storage
    end

    it "doesn't sync a storage root whose device directory doesn't exist" do
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(JSON.generate({storage_volumes: [vol_1_params]}))
      sv_1 = instance_double(StorageVolume)
      expect(StorageVolume).to receive(:new).with("test", vol_1_params).and_return(sv_1)
      expect(sv_1).to receive(:purge_vhost_backend)
      expect(sv_1).to receive(:storage_root).and_return("/var/storage/devices/missing/test")
      expect(FileUtils).to receive(:rm_r).with("/var/storage/devices/missing/test").and_raise(Errno::ENOENT)
      expect(File).to receive(:open).with("/var/storage/devices/missing").and_raise(Errno::ENOENT)

      vs.purge_storage
    end

    it "exits silently if vm hasn't been created yet" do
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(false)
      expect { vs.purge_storage }.not_to raise_error
    end

    it "binds gpus to nvidia when gpu_partition_id is present" do
      params = JSON.generate({
        "gpu_partition_id" => "gpu-partition-123",
        "pci_devices" => [["00:01.0", "1"], ["00:01.1", "2"], ["00:02.0", "3"]],
        "storage_volumes" => [],
      })
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(params)
      expect(vs).to receive(:bind_driver).with("00:01.0", "nvidia")
      expect(vs).to receive(:bind_driver).with("00:02.0", "nvidia")

      vs.purge_storage
    end

    it "tolerates a missing pci_devices key when gpu_partition_id is present" do
      params = JSON.generate({
        "gpu_partition_id" => "gpu-partition-123",
        "storage_volumes" => [],
      })
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(params)
      expect(vs).not_to receive(:bind_driver)

      vs.purge_storage
    end

    it "does not bind any driver when gpu_partition_id is absent" do
      params = JSON.generate({
        "pci_devices" => [["00:01.0", "1"]],
        "storage_volumes" => [],
      })
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(params)
      expect(vs).not_to receive(:bind_driver)

      vs.purge_storage
    end
  end

  describe "#setup_veths_6" do
    let(:guest_ephemeral) { NetAddr.parse_net("fddf:53d2:4c89:2305::/65") }
    let(:clover_ephemeral) { NetAddr.parse_net("fddf:53d2:4c89:2305:8000::/65") }
    let(:gua) { "fddf:53d2:4c89:2305:46a0::/79" }

    it "sets up veths without ndp" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "cat", "/sys/class/net/vethitest/address").and_return("3e:bd:a5:96:f7:b9\n")
      expect(File).to receive(:read).with("/sys/class/net/vethotest/address").and_return("3e:bd:a5:96:f7:b9\n")
      expect(vs).to receive(:_run_command).with("ip", "link", "set", "dev", "vethotest", "up")
      expect(vs).to receive(:_run_command).with("ip", "route", "replace", "fddf:53d2:4c89:2305:46a0::/79", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "vethotest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fddf:53d2:4c89:2305:8000::/65", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "dev", "vethitest", "up")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "2000::/3", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "vethitest")
      vs.setup_veths_6(guest_ephemeral, clover_ephemeral, gua, false)
    end

    it "sets up ndp proxy routes when ndp_needed is true" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "cat", "/sys/class/net/vethitest/address").and_return("3e:bd:a5:96:f7:b9\n")
      expect(File).to receive(:read).with("/sys/class/net/vethotest/address").and_return("3e:bd:a5:96:f7:b9\n")
      expect(vs).to receive(:_run_command).with("ip", "-6", "neigh", "add", "proxy", "fddf:53d2:4c89:2305::2", "dev", "eth0")
      expect(vs).to receive(:_run_command).with("ip", "-6", "neigh", "add", "proxy", "fddf:53d2:4c89:2305:8000::", "dev", "eth0")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fddf:53d2:4c89:2305:8000::/65", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "dev", "vethitest", "up")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "2000::/3", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "link", "set", "dev", "vethotest", "up")
      routes = JSON.generate([{"dst" => "default", "dev" => "eth0"}])
      expect(vs).to receive(:_run_command).with("ip -j route").and_return(routes)
      expect(vs).to receive(:_run_command).with("ip", "route", "replace", "fddf:53d2:4c89:2305:46a0::/79", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "vethotest")
      vs.setup_veths_6(guest_ephemeral, clover_ephemeral, gua, true)
    end
  end

  describe "#setup_taps_6" do
    it "sets up tap routes for each NIC" do
      gua = "fddf:53d2:4c89:2305:46a0::/79"
      nics = [VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest", "3e:bd:a5:96:f7:b9", "10.0.0.254/32")]
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fddf:53d2:4c89:2305:46a0::1/80", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "10.0.0.2", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "fddf:53d2:4c89:2305:46a0::/80", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "del", "fddf:53d2:4c89:2305:46a0::/80", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "dev", "nctest", "up")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fd48:666c:a296:ce4b:2cc6::1/79", "dev", "nctest", "noprefixroute")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "fd48:666c:a296:ce4b:2cc6::/79", "via", "fe80::3cbd:a5ff:fe96:f7b9", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fd00:0b1c:100d:5AFE:CE::", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "fd00:0b1c:100d:53::", "dev", "nctest")
      vs.setup_taps_6(gua, nics, "10.0.0.2")
    end
  end

  describe "#routes4" do
    let(:nics) { [VmSetup::Nic.new(nil, nil, "nctest", nil, nil)] }

    it "sets up routes with ip4" do
      # With ip4="10.0.0.2/32" and ip4_local="10.0.0.0/31":
      #   vm = "10.0.0.2/32", vetho = "10.0.0.0", vethi = "10.0.0.2"
      expect(vs).to receive(:_run_command).with("ip", "addr", "replace", "10.0.0.0/32", "dev", "vethotest")
      expect(vs).to receive(:_run_command).with("ip", "route", "replace", "10.0.0.2/32", "dev", "vethotest")
      expect(vs).to receive(:_run_command).with("echo 1 > /proc/sys/net/ipv4/conf/vethotest/proxy_arp")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "10.0.0.2/32", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "10.0.0.0", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "10.0.0.2/32", "dev", "nctest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "default", "via", "10.0.0.0", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip netns exec test bash -c echo\\ 1\\ \\>\\ /proc/sys/net/ipv4/conf/nctest/proxy_arp")
      expect(vs).to receive(:_run_command).with("ip netns exec test bash -c echo\\ 1\\ \\>\\ /proc/sys/net/ipv4/conf/vethitest/proxy_arp")
      vs.routes4("10.0.0.2/32", "10.0.0.0/31", nics)
    end

    it "skips ip4 route when ip4 is nil" do
      expect(vs).to receive(:_run_command).with("ip", "addr", "replace", "10.0.0.0/32", "dev", "vethotest")
      expect(vs).to receive(:_run_command).with("echo 1 > /proc/sys/net/ipv4/conf/vethotest/proxy_arp")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "10.0.0.2/32", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "10.0.0.0", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "default", "via", "10.0.0.0", "dev", "vethitest")
      expect(vs).to receive(:_run_command).with("ip netns exec test bash -c echo\\ 1\\ \\>\\ /proc/sys/net/ipv4/conf/vethitest/proxy_arp")
      expect(vs).to receive(:_run_command).with("ip netns exec test bash -c echo\\ 1\\ \\>\\ /proc/sys/net/ipv4/conf/nctest/proxy_arp")
      vs.routes4(nil, "10.0.0.1/31", nics)
    end
  end

  describe "#update_via_routes" do
    it "returns immediately for /32 prefix nics" do
      nics = [VmSetup::Nic.new(nil, "10.0.0.1/32", "nctest", nil, nil)]
      expect(vs).not_to receive(:_run_command)
      vs.update_via_routes(nics)
    end

    it "updates routes for non-/32 nics when tap is ready" do
      nics = [VmSetup::Nic.new(nil, "10.0.0.0/30", "nctest", nil, nil)]
      expect(vs).to receive(:_run_command).with("ip -n test link | grep -E '^[0-9]+: nc[^:]+:' | grep -q 'state UP' && echo UP || echo DOWN").and_return("UP\n")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "10.0.0.0/30", "via", "10.0.0.1", "dev", "nctest")
      vs.update_via_routes(nics)
    end

    it "raises when tap never becomes ready" do
      nics = [VmSetup::Nic.new(nil, "10.0.0.0/30", "nctest", nil, nil)]
      expect(vs).to receive(:_run_command).with("ip -n test link | grep -E '^[0-9]+: nc[^:]+:' | grep -q 'state UP' && echo UP || echo DOWN").and_return("DOWN\n").at_least(:once)
      expect(vs).to receive(:sleep).at_least(:once)
      expect { vs.update_via_routes(nics) }.to raise_error(/tap device not ready/)
    end

    it "skips route update for /32 nics when mixed with non-/32 nics" do
      nics = [
        VmSetup::Nic.new(nil, "10.0.0.0/30", "nctest1", nil, nil),
        VmSetup::Nic.new(nil, "10.0.0.5/32", "nctest2", nil, nil),
      ]
      expect(vs).to receive(:_run_command).with("ip -n test link | grep -E '^[0-9]+: nc[^:]+:' | grep -q 'state UP' && echo UP || echo DOWN").and_return("UP\n")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "route", "replace", "10.0.0.0/30", "via", "10.0.0.1", "dev", "nctest1")
      vs.update_via_routes(nics)
    end
  end

  describe "#prepare_gpus" do
    it "resets PCI devices ending in .0 and chowns vfio groups" do
      pci_devices = [["00:00.0", "1"], ["00:00.1", "2"]]
      expect(File).to receive(:write).with("/sys/bus/pci/devices/0000:00:00.0/reset", "1")
      expect(vs).to receive(:chown_vfio).with("1")
      expect(vs).not_to receive(:bind_driver)
      vs.prepare_gpus(pci_devices, nil)
    end

    it "chowns the vfio groups of the ib devices too, each group once" do
      setup = vs.class.new("test", ib_devices: [["03:00.0", "1", "1"], ["19:00.0", "3", "2"]])
      expect(File).to receive(:write).with("/sys/bus/pci/devices/0000:04:00.0/reset", "1")
      expect(File).to receive(:write).with("/sys/bus/pci/devices/0000:1c:00.0/reset", "1")
      %w[1 2 3].each { |group| expect(setup).to receive(:chown_vfio).with(group).once }
      setup.prepare_gpus([["04:00.0", "1"], ["1c:00.0", "2"]], nil)
    end

    it "calls fmpm with gpu_partition_id when present" do
      expect(vs).to receive(:_run_command).with("/usr/bin/fmpm", "-a", "3", expect: [0, 239])
      vs.prepare_gpus([], 3)
    end

    it "does nothing when pci_devices is empty and no gpu_partition_id" do
      expect(vs).not_to receive(:_run_command)
      expect(File).not_to receive(:write)
      vs.prepare_gpus([], nil)
    end

    it "binds gpus to vfio-pci and activates the partition when gpu_partition_id is present" do
      pci_devices = [["00:01.0", "1"], ["00:01.1", "2"]]
      expect(File).to receive(:write).with("/sys/bus/pci/devices/0000:00:01.0/reset", "1")
      expect(vs).to receive(:_run_command).with("/usr/bin/fmpm", "-a", "3", expect: [0, 239])
      expect(vs).to receive(:bind_driver).with("00:01.0", "vfio-pci")
      expect(vs).to receive(:chown_vfio).with("1")
      vs.prepare_gpus(pci_devices, 3)
    end

    it "resets devices before activating the partition" do
      expect(File).to receive(:write).with("/sys/bus/pci/devices/0000:00:01.0/reset", "1").ordered
      expect(vs).to receive(:_run_command).with("/usr/bin/fmpm", "-a", "3", expect: [0, 239]).ordered
      expect(vs).to receive(:bind_driver).with("00:01.0", "vfio-pci").ordered
      expect(vs).to receive(:chown_vfio).with("1").ordered
      vs.prepare_gpus([["00:01.0", "1"]], 3)
    end
  end

  describe "#allow_iommufd" do
    let(:pci_devices) { [["04:00.0", "1"], ["1c:00.0", "2"]] }

    def qemu_setup(qemu: "11.1.2", kernel: "7.0.0-48-generic", ib_devices: [])
      setup = vs.class.new("test", hypervisor: "qemu", ib_devices: ib_devices)
      allow(setup).to receive(:_run_command).with("qemu-system-#{Arch.render(x64: "x86_64", arm64: "aarch64")}", "--version").and_return("QEMU emulator version #{qemu}\n")
      allow(setup).to receive(:_run_command).with("uname -r").and_return("#{kernel}\n")
      setup
    end

    it "gives the vm user access to iommufd and to the GPUs and NICs" do
      setup = qemu_setup(ib_devices: [["03:00.0", "1", "1"]])
      expect(Etc).to receive(:getgrnam).with("kvm").and_return(instance_double(Etc::Group, gid: 991))
      expect(File).to receive(:chown).with(nil, 991, "/dev/iommu")
      %w[04:00.0 1c:00.0 03:00.0].each { |bdf| expect(setup).to receive(:chown_vfio_device).with(bdf) }
      setup.allow_iommufd(pci_devices)
    end

    it "does nothing for a VM without GPUs, or with Cloud Hypervisor" do
      expect(File).not_to receive(:chown)
      expect(vs).not_to receive(:_run_command)
      vs.allow_iommufd(pci_devices)
      vs.class.new("test", hypervisor: "qemu").allow_iommufd([])
    end

    it "does nothing if the host's QEMU or kernel can't map device memory with iommufd" do
      expect(File).not_to receive(:chown)
      qemu_setup(qemu: "11.0.3").allow_iommufd(pci_devices)
      qemu_setup(qemu: "8.2.2 (Debian 1:8.2.2+ds-0ubuntu1)").allow_iommufd(pci_devices)
      qemu_setup(kernel: "6.8.0-90-generic").allow_iommufd(pci_devices)
      qemu_setup(kernel: "6.18.3").allow_iommufd(pci_devices)
    end

    it "supports the oldest QEMU and kernel that can" do
      expect(qemu_setup(qemu: "11.1.0", kernel: "6.19.0-1-generic").iommufd?(pci_devices)).to be true
    end
  end

  describe "#deactivate_gpu_partition" do
    it "calls fmpm -d when gpu_partition_id is present" do
      params = JSON.generate({
        "gpu_partition_id" => 3,
        "storage_volumes" => [],
      })
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(params)
      expect(vs).to receive(:_run_command).with("/usr/bin/fmpm", "-d", "3", expect: [0, 238])
      vs.deactivate_gpu_partition
    end

    it "does nothing when gpu_partition_id is absent" do
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(true)
      expect(File).to receive(:read).with("/vm/test/prep.json").and_return(JSON.generate({"storage_volumes" => []}))
      expect(vs).not_to receive(:_run_command)
      vs.deactivate_gpu_partition
    end

    it "exits silently if vm hasn't been created yet" do
      expect(File).to receive(:exist?).with("/vm/test/prep.json").and_return(false)
      expect(vs).not_to receive(:_run_command)
      expect { vs.deactivate_gpu_partition }.not_to raise_error
    end
  end

  describe "#bind_driver" do
    let(:dev) { "/sys/bus/pci/devices/0000:00:01.0" }

    it "returns early when the device is already bound to the driver" do
      expect(File).to receive(:readlink).with("#{dev}/driver").and_return("../../../../bus/pci/drivers/nvidia")
      expect(File).not_to receive(:write)
      vs.bind_driver("00:01.0", "nvidia")
    end

    it "overrides, unbinds and reprobes when bound to another driver" do
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_return("../../drivers/nvidia", "../../drivers/vfio-pci")
      expect(File).to receive(:write).with("#{dev}/driver_override", "vfio-pci")
      expect(File).to receive(:symlink?).with("#{dev}/driver").and_return(true)
      expect(File).to receive(:write).with("#{dev}/driver/unbind", "0000:00:01.0")
      expect(File).to receive(:write).with("/sys/bus/pci/drivers_probe", "0000:00:01.0")
      vs.bind_driver("00:01.0", "vfio-pci")
    end

    it "binds a device that has no driver at all" do
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_raise(Errno::ENOENT).ordered
      expect(File).to receive(:write).with("#{dev}/driver_override", "vfio-pci")
      expect(File).to receive(:symlink?).with("#{dev}/driver").and_return(false)
      expect(File).not_to receive(:write).with("#{dev}/driver/unbind", anything)
      expect(File).to receive(:write).with("/sys/bus/pci/drivers_probe", "0000:00:01.0")
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_return("../../drivers/vfio-pci").ordered
      vs.bind_driver("00:01.0", "vfio-pci")
    end

    it "raises when the device ends up on the wrong driver" do
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_raise(Errno::ENOENT).ordered
      expect(File).to receive(:write).with("#{dev}/driver_override", "vfio-pci")
      expect(File).to receive(:symlink?).with("#{dev}/driver").and_return(false)
      expect(File).to receive(:write).with("/sys/bus/pci/drivers_probe", "0000:00:01.0")
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_return("../../drivers/nvidia").ordered
      expect { vs.bind_driver("00:01.0", "vfio-pci") }
        .to raise_error("bind failed: 0000:00:01.0 bound to nvidia, expected vfio-pci")
    end

    it "raises when no driver claims the device after probing" do
      expect(File).to receive(:readlink).with("#{dev}/driver").and_raise(Errno::ENOENT).twice
      expect(File).to receive(:write).with("#{dev}/driver_override", "vfio-pci")
      expect(File).to receive(:symlink?).with("#{dev}/driver").and_return(false)
      expect(File).to receive(:write).with("/sys/bus/pci/drivers_probe", "0000:00:01.0")
      expect { vs.bind_driver("00:01.0", "vfio-pci") }
        .to raise_error("bind failed: 0000:00:01.0 bound to nothing, expected vfio-pci")
    end
  end

  describe "#current_driver" do
    let(:dev) { "/sys/bus/pci/devices/0000:00:01.0" }

    it "returns the basename of the driver symlink" do
      expect(File).to receive(:readlink).with("#{dev}/driver")
        .and_return("../../../../bus/pci/drivers/vfio-pci")
      expect(vs.current_driver(dev)).to eq("vfio-pci")
    end

    it "returns nil when the device has no driver" do
      expect(File).to receive(:readlink).with("#{dev}/driver").and_raise(Errno::ENOENT)
      expect(vs.current_driver(dev)).to be_nil
    end
  end

  describe "#chown_vfio" do
    it "chowns the iommu group and vfio device to the vm user" do
      expect(Etc).to receive(:getpwnam).with("test").and_return(instance_double(Etc::Passwd, uid: 1001))
      expect(Etc).to receive(:getgrnam).with("test").and_return(instance_double(Etc::Group, gid: 1002))
      expect(File).to receive(:chown).with(1001, 1002, "/sys/kernel/iommu_groups/7", "/dev/vfio/7")
      vs.chown_vfio("7")
    end
  end

  describe "#chown_vfio_device" do
    it "chowns the vfio device to the vm user" do
      expect(Dir).to receive(:children).with("/sys/bus/pci/devices/0000:1c:00.0/vfio-dev").and_return(["vfio10"])
      expect(Etc).to receive(:getpwnam).with("test").and_return(instance_double(Etc::Passwd, uid: 1001))
      expect(Etc).to receive(:getgrnam).with("test").and_return(instance_double(Etc::Group, gid: 1002))
      expect(File).to receive(:chown).with(1001, 1002, "/dev/vfio/devices/vfio10")
      vs.chown_vfio_device("1c:00.0")
    end
  end

  describe "#no_valid_ch_version / #no_valid_firmware_version" do
    it "raises when no valid cloud hypervisor version is given" do
      expect { described_class.new("test", ch_version: "nonexistent-version") }.to raise_error("no valid cloud hypervisor version")
    end

    it "raises when no valid firmware version is given" do
      # Bypass ch_version check by overriding no_valid_ch_version to return nil
      klass = Class.new(VmSetup) do
        def no_valid_ch_version
          nil
        end
      end
      expect { klass.new("test", firmware_version: "nonexistent-fw") }.to raise_error("no valid cloud hypervisor firmware version")
    end
  end

  describe "#prep" do
    it "calls all setup steps in parallel threads" do
      expect(vs).to receive(:cloudinit)
      expect(vs).to receive(:setup_networking)
      expect(vs).to receive(:storage)
      expect(vs).to receive(:hugepages)
      expect(vs).to receive(:prepare_gpus)
      expect(vs).to receive(:install_systemd_unit)
      expect(vs).to receive(:start_systemd_unit)
      expect(vs).to receive(:update_via_routes)
      expect(vs).to receive(:enable_bursting).with("some.slice", 100)

      vs.prep(
        "user", ["key"],
        [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")],
        "fddf::/79", "10.0.0.1/32", "10.0.0.0/31", 2, "1:1:1:2", 4,
        false, [], {}, nil, [], "ubuntu-noble", "10.0.0.2", "some.slice", 50, 100, nil, false, nil,
      )
    end

    it "skips enable_bursting when cpu_burst_percent_limit is 0" do
      expect(vs).to receive(:cloudinit)
      expect(vs).to receive(:setup_networking)
      expect(vs).to receive(:storage)
      expect(vs).to receive(:hugepages)
      expect(vs).to receive(:prepare_gpus)
      expect(vs).to receive(:install_systemd_unit)
      expect(vs).to receive(:start_systemd_unit)
      expect(vs).to receive(:update_via_routes)
      expect(vs).not_to receive(:enable_bursting)

      vs.prep(
        "user", ["key"],
        [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")],
        "fddf::/79", "10.0.0.1/32", "10.0.0.0/31", 2, "1:1:1:2", 4,
        false, [], {}, nil, [], "ubuntu-noble", "10.0.0.2", "some.slice", 50, 0, nil, false, nil,
      )
    end
  end

  describe "#reassign_ip6" do
    it "calls all setup steps sequentially" do
      expect(vs).to receive(:cloudinit)
      expect(vs).to receive(:setup_networking)
      expect(vs).to receive(:hugepages)
      expect(vs).to receive(:storage)
      expect(vs).to receive(:install_systemd_unit)
      expect(vs).to receive(:start_systemd_unit)
      expect(vs).to receive(:update_via_routes)
      expect(vs).to receive(:enable_bursting).with("s.slice", 50)

      vs.reassign_ip6(
        "user", ["key"],
        [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")],
        "fddf::/79", "10.0.0.1/32", "10.0.0.0/31", 2, "1:1:1:2", 4,
        false, [], {}, nil, [], "ubuntu-noble", "10.0.0.2", "s.slice", 50, 50, false, nil,
      )
    end

    it "skips enable_bursting when cpu_burst_percent_limit is 0" do
      expect(vs).to receive(:cloudinit)
      expect(vs).to receive(:setup_networking)
      expect(vs).to receive(:hugepages)
      expect(vs).to receive(:storage)
      expect(vs).to receive(:install_systemd_unit)
      expect(vs).to receive(:start_systemd_unit)
      expect(vs).to receive(:update_via_routes)
      expect(vs).not_to receive(:enable_bursting)

      vs.reassign_ip6(
        "user", ["key"],
        [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")],
        "fddf::/79", "10.0.0.1/32", "10.0.0.0/31", 2, "1:1:1:2", 4,
        false, [], {}, nil, [], "ubuntu-noble", "10.0.0.2", "s.slice", 50, 0, false, nil,
      )
    end
  end

  describe "#generate_nat4_rules" do
    it "returns nil when ip4 is nil" do
      expect(vs.send(:generate_nat4_rules, nil, "10.0.0.1/24", "169.254.0.10/32")).to be_nil
    end

    it "uses nth(1) for non-/32 private_ip" do
      result = vs.send(:generate_nat4_rules, "1.2.3.4/32", "192.168.1.0/24", "169.254.0.10/32")
      expect(result).to include("dnat to 192.168.1.1")
    end

    it "NATs dnsmasq's vethi-sourced DNS queries to the public IPv4" do
      result = vs.send(:generate_nat4_rules, "1.2.3.4/32", "192.168.1.0/24", "169.254.0.10/32")
      expect(result).to include("ip saddr 169.254.0.11 udp dport 53 snat to 1.2.3.4")
      expect(result).to include("ip saddr 169.254.0.11 tcp dport 53 snat to 1.2.3.4")
    end
  end

  describe "#apply_nftables" do
    it "flushes and reloads nftables in the vm netns" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "nft", "flush", "ruleset")
      vps = instance_spy(VmPath, nftables_conf: "/vm/test/nftables.conf")
      expect(vs).to receive(:vp).and_return(vps)
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "nft", "-f", "/vm/test/nftables.conf")
      vs.send(:apply_nftables)
    end
  end

  describe "#forwarding" do
    it "enables forwarding in the vm netns" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "sysctl", "-w", "net.ipv6.conf.all.forwarding=1")
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "sysctl", "-w", "net.ipv4.conf.all.forwarding=1")
      expect(vs).to receive(:_run_command).with("ip", "netns", "exec", "test", "sysctl", "-w", "net.ipv4.ip_forward=1")
      vs.send(:forwarding)
    end
  end

  describe "#cloudinit with special cases" do
    let(:vps) { mock_vm_path.new("test") }
    let(:nics) { [VmSetup::Nic.new("fd48:666c:a296:ce4b:2cc6::/79", "192.168.5.50/32", "nctest", "3e:bd:a5:96:f7:b9", "10.0.0.254/32")] }

    before do
      allow(vs).to receive(:vp).and_return(vps)
      allow(vs).to receive(:write_user_data)
      expect(vs).to receive(:_run_command).with("mkdosfs", "-n", "CIDATA", "-C", "/vm/test/cloudinit.img", "128")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/user-data", "::")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/meta-data", "::")
      expect(vs).to receive(:_run_command).with("mcopy", "-oi", "/vm/test/cloudinit.img", "-s", "/vm/test/network-config", "::")
      allow(vs).to receive(:rm_if_exists)
      allow(FileUtils).to receive(:chmod)
      allow(FileUtils).to receive(:chown)
    end

    it "includes github runner dnsmasq address entries for github boot images" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "github-ubuntu-noble", "10.0.0.2", ipv6_disabled: false)
      dnsmasq_conf = vps.writes["dnsmasq.conf"]
      expect(dnsmasq_conf).to include("address=/ubicloudhostplaceholder.blob.core.windows.net/")
      expect(dnsmasq_conf).to include("address=/.docker.io/::")
      expect(dnsmasq_conf).to include("dhcp-option=26,1500\n")
    end

    it "serves dns from dnsmasq with ipv4 upstreams when ipv6 is disabled" do
      vs.cloudinit("user", ["key"], "fddf:53d2:4c89:2305:46a0::/79", nics, nil, "ubuntu-noble", "10.0.0.2", ipv6_disabled: true)
      expect(vps.writes["dnsmasq.conf"]).to include("dhcp-option=26,1400\n")
      expect(vps.writes["dnsmasq.conf"]).to end_with(<<~DNS)
        all-servers
        server=8.8.8.8
        server=1.1.1.1
        server=/github.com/8.8.8.8
        dhcp-option=6,10.0.0.2
        listen-address=10.0.0.2
        dhcp-option=54,10.0.0.2

      DNS
    end
  end

  describe "#install_systemd_unit with unsupported hypervisor" do
    it "raises on unsupported hypervisor" do
      vs.instance_variable_set(:@hypervisor, "kvm")
      vps = instance_spy(VmPath)
      expect(vs).to receive(:vp).and_return(vps)
      expect { vs.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [], "system.slice", 0, "ubuntu-noble") }.to raise_error(/unsupported hypervisor kvm/)
    end
  end

  describe "#build_ch_service with version < 36 and pci devices" do
    it "uses separate --device flags for each pci device" do
      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("35.1", "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      storage_params = []
      args = [2, "1:1:1:2", 2, storage_params, [], [["00:01.0", "1"], ["00:02.0", "2"]], "system.slice", 0, "ubuntu-noble"]

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        # v < 36: each device gets its own --device prefix
        expect(content).to include("--device path=/sys/bus/pci/devices/0000:00:01.0/ --device path=/sys/bus/pci/devices/0000:00:02.0/")
      }
    end
  end

  describe "#build_ch_service with version >= 36" do
    it "joins all disk params with a single --disk flag" do
      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("36.0", "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      storage_params = [
        {"disk_index" => 0, "device_id" => "vol_0", "encrypted" => true, "vhost_block_backend_version" => "v0.4.0"},
      ]
      args = [2, "1:1:1:2", 2, storage_params, [VmSetup::Nic.new("fd00::/64", "10.0.0.1/32", "tap0", "02:aa:bb:cc:dd:01", "10.0.0.254/32")], [["00:01.0", "1"]], "system.slice", 0, "ubuntu-noble"]

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("--disk ")
        expect(content).to include("--device path=/sys/bus/pci/devices/0000:00:01.0/")
        expect(content).not_to include("--device path=\n")
      }
    end
  end

  describe "runner metrics" do
    def install_runner_unit(ch_version, runner_metrics: true)
      vs.instance_variable_set(:@runner_metrics, runner_metrics)
      vs.instance_variable_set(:@ch_version, CloudHypervisor::Version.new(ch_version, "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version, CloudHypervisor::Firmware.new("202311", "sha256"))
      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [], "system.slice", 0, "github-ubuntu-2404")
    end

    it "gives runner VMs a zeroed metrics disk in a fixed PCI slot and an agent that reads it as its own user" do
      vps = mock_vm_path.new("test")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      expect(FileUtils).to receive(:mkdir_p).with("/opt/runner-metrics/host/bin")
      expect(FileUtils).to receive(:mkdir_p).with("/opt/runner-metrics/host/lib")
      expect(FileUtils).to receive(:mkdir_p).with("/opt/runner-metrics/common/lib")
      expect(vs).to receive(:safe_write_to_file).with("/opt/runner-metrics/host/bin/runner-metrics-agent", File.read(File.expand_path("../bin/runner-metrics-agent", __dir__)), perm: 0o755)
      expect(vs).to receive(:safe_write_to_file).with("/opt/runner-metrics/host/lib/runner_metrics_agent.rb", File.read(File.expand_path("../lib/runner_metrics_agent.rb", __dir__)), perm: 0o644)
      expect(vs).to receive(:safe_write_to_file).with("/opt/runner-metrics/common/lib/runner_metrics_entry.rb", File.read(File.expand_path("../../common/lib/runner_metrics_entry.rb", __dir__)), perm: 0o644)
      expect(FileUtils).to receive(:mkdir_p).with("/var/lib/runner-metrics")
      expect(FileUtils).to receive(:touch).with("/var/lib/runner-metrics/test.raw")
      expect(FileUtils).to receive(:chown).with("test", "test", "/var/lib/runner-metrics/test.raw")
      expect(FileUtils).to receive(:chmod).with(0o600, "/var/lib/runner-metrics/test.raw")

      install_runner_unit("53.0")

      service = vps.writes["test.service"]
      expect(service).to include("Wants=test-metrics.service\n")
      expect(service).to include("--disk path=/vm/test/cloudinit.img path=/var/lib/runner-metrics/test.raw,serial=ubicloud-metrics,image_type=raw,pci_device_id=30 \\\n")
      expect(service).to include("ExecStartPre=/usr/bin/truncate -s 0 /var/lib/runner-metrics/test.raw\nExecStartPre=/usr/bin/truncate -s 524288 /var/lib/runner-metrics/test.raw\nExecStartPre=/usr/bin/rm -f /vm/test/ch-api.sock\n")
      expect(vps.writes["test-metrics.service"]).to eq(<<~SERVICE)
        [Unit]
        Description=Runner metrics agent for test
        After=test.service
        BindsTo=test.service
        PartOf=test.service
        CollectMode=inactive-or-failed

        [Service]
        DynamicUser=yes
        OpenFile=/var/lib/runner-metrics/test.raw:metrics-disk:read-only
        RuntimeDirectory=runner-metrics/test
        RuntimeDirectoryMode=0770
        ExecStartPre=+/usr/bin/setfacl -m u:rhizome:rwx,d:u:rhizome:rw /run/runner-metrics/test
        ExecStart=/opt/runner-metrics/host/bin/runner-metrics-agent /run/runner-metrics/test
        MemoryMax=64M
        CPUQuota=10%
        ProtectHome=yes
        ProtectProc=invisible
        PrivateNetwork=yes
        PrivateDevices=yes
        ProtectKernelTunables=yes
        ProtectKernelModules=yes
        ProtectControlGroups=yes
      SERVICE
    end

    it "gives runner VMs no metrics disk on versions that can't pin its PCI slot" do
      vps = mock_vm_path.new("test")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      install_runner_unit("46.0")

      expect(vps.writes["test.service"]).to include("--disk path=/vm/test/cloudinit.img \\\n")
      expect(vps.writes.keys).to eq(["test-dnsmasq.service", "test.service"])
    end

    it "gives runner VMs without runner metrics no metrics disk" do
      vps = mock_vm_path.new("test")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      install_runner_unit("53.0", runner_metrics: false)

      expect(vps.writes["test.service"]).to include("--disk path=/vm/test/cloudinit.img \\\n")
      expect(vps.writes.keys).to eq(["test-dnsmasq.service", "test.service"])
    end
  end

  describe "#build_ch_service with hugepages disabled" do
    it "uses shared=on instead of hugepages when hugepages is false" do
      vs.instance_variable_set(:@hugepages, false)

      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("36.0", "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [], "system.slice", 0, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("shared=on")
        expect(content).not_to include("hugepages=on")
      }
    end
  end

  describe "#install_systemd_unit with non-zero cpu_percent_limit" do
    it "includes CPUQuota when cpu_percent_limit is non-zero" do
      vps = instance_spy(VmPath,
        ch_api_sock: "/tmp/ch.sock",
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)

      vs.instance_variable_set(:@ch_version,
        CloudHypervisor::Version.new("36.0", "sha256_ch_bin", "sha256_ch_remote"))
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      vs.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [], "system.slice", 50, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("CPUQuota=50%")
      }
    end
  end

  describe "#build_qemu_service without hugepages" do
    it "uses -m flag instead of memory-backend-memfd when hugepages is false" do
      vs.instance_variable_set(:@hypervisor, "qemu")
      vs.instance_variable_set(:@hugepages, false)

      vps = instance_spy(VmPath,
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:cpu_vendor).and_return("GenuineIntel")

      storage_params = []
      args = [2, "1:1:1:2", 2, storage_params, [], [], "system.slice", 0, "ubuntu-noble"]
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("-m 2G")
        expect(content).not_to include("memory-backend-memfd")
      }
    end
  end

  describe "#build_qemu_service with pci devices" do
    def install_with(iommufd:)
      vs.instance_variable_set(:@hypervisor, "qemu")

      vps = instance_spy(VmPath,
        serial_log: "/vm/test/serial.log",
        cloudinit_img: "/vm/test/cloudinit.img")
      expect(vs).to receive(:vp).and_return(vps).at_least(:once)
      vs.instance_variable_set(:@firmware_version,
        CloudHypervisor::Firmware.new("202311", "sha256"))

      expect(vs).to receive(:_run_command).with("systemctl daemon-reload")
      expect(vs).to receive(:cpu_vendor).and_return("GenuineIntel")

      storage_params = []
      pci_devices = [["00:01.0", "1"], ["00:02.0", "2"]]
      args = [2, "1:1:1:2", 2, storage_params, [], pci_devices, "system.slice", 0, "ubuntu-noble"]
      expect(vs).to receive(:iommufd?).with(pci_devices).and_return(iommufd)
      expect(vs).to receive(:allow_iommufd).with(pci_devices)
      vs.send(:install_systemd_unit, *args)

      expect(vps).to have_received(:write_systemd_service) { |content| yield content }
    end

    it "adds pcie-root-port and vfio-pci devices that use iommufd" do
      install_with(iommufd: true) do |content|
        expect(content).to include(<<~QEMU.gsub("\n", " \\\n"))
          -object iommufd,id=iommufd0
          -device pcie-root-port,id=rp1,slot=1,chassis=1,bus=pcie.0,hotplug=off
          -device vfio-pci,host=0000:00:01.0,bus=rp1,addr=0x0,iommufd=iommufd0
          -device pcie-root-port,id=rp2,slot=2,chassis=2,bus=pcie.0,hotplug=off
          -device vfio-pci,host=0000:00:02.0,bus=rp2,addr=0x0,iommufd=iommufd0
        QEMU
      end
    end

    it "uses the vfio groups if the host doesn't support iommufd" do
      install_with(iommufd: false) do |content|
        expect(content).to include(<<~QEMU.gsub("\n", " \\\n"))
          -device pcie-root-port,id=rp1,slot=1,chassis=1,bus=pcie.0,hotplug=off
          -device vfio-pci,host=0000:00:01.0,bus=rp1,addr=0x0
        QEMU
        expect(content).not_to include("iommufd")
      end
    end
  end

  describe "#build_qemu_service with ib devices" do
    let(:vps) { instance_spy(VmPath, serial_log: "/vm/test/serial.log", cloudinit_img: "/vm/test/cloudinit.img") }

    def qemu_setup(ib_devices)
      setup = vs.class.new("test", hypervisor: "qemu", ib_devices: ib_devices)
      allow(setup).to receive_messages(vp: vps, cpu_vendor: "GenuineIntel", kernel_version: Gem::Version.new("7.0"), allow_iommufd: nil)
      setup
    end

    def expect_qemu_version(setup, version)
      expect(setup).to receive(:_run_command).with("qemu-system-#{Arch.render(x64: "x86_64", arm64: "aarch64")}", "--version")
        .and_return("QEMU emulator version #{version}\nCopyright (c) 2003-2026 Fabrice Bellard and the QEMU Project developers\n")
    end

    it "puts each GPU and the NICs paired with it behind one PCIe switch, and uses iommufd for all devices" do
      setup = qemu_setup([["19:00.0", 101, 104]])
      expect_qemu_version(setup, "11.2.0")
      expect(setup).to receive(:_run_command).with("systemctl daemon-reload")

      pci_devices = [["1c:00.0", 104], ["42:00.0", 72]]
      setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], pci_devices, "system.slice", 0, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include(<<~QEMU.gsub("\n", " \\\n").strip)
          -object iommufd,id=iommufd0
          -device pcie-root-port,id=rp1,slot=1,chassis=1,bus=pcie.0,hotplug=off,speed=32,width=16
          -device pcie-upstream-port,id=up1,bus=rp1,speed=32,width=16
          -device pcie-downstream-port,id=dp1-0,slot=0,chassis=101,bus=up1,addr=0x0,hotplug=off,speed=64,width=16
          -device vfio-pci,host=0000:1c:00.0,bus=dp1-0,addr=0x0,rombar=0,iommufd=iommufd0
          -device pcie-downstream-port,id=dp1-1,slot=1,chassis=101,bus=up1,addr=0x1,hotplug=off,speed=64,width=16
          -device vfio-pci,host=0000:19:00.0,bus=dp1-1,addr=0x0,rombar=0,iommufd=iommufd0
          -device pcie-root-port,id=rp2,slot=2,chassis=2,bus=pcie.0,hotplug=off
          -device vfio-pci,host=0000:42:00.0,bus=rp2,addr=0x0,rombar=0,iommufd=iommufd0
        QEMU
      }
    end

    it "uses the vfio groups if the host's kernel doesn't support iommufd" do
      setup = qemu_setup([["19:00.0", 101, 104]])
      allow(setup).to receive(:kernel_version).and_return(Gem::Version.new("6.17"))
      expect_qemu_version(setup, "11.2.0")
      expect(setup).to receive(:_run_command).with("systemctl daemon-reload")

      setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [["1c:00.0", 104]], "system.slice", 0, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include("-device vfio-pci,host=0000:1c:00.0,bus=dp1-0,addr=0x0,rombar=0 \\\n")
        expect(content).to include("-device vfio-pci,host=0000:19:00.0,bus=dp1-1,addr=0x0,rombar=0 \\\n")
        expect(content).not_to include("iommufd")
      }
    end

    it "fails if the host's QEMU has no PCIe switch with configurable link speeds" do
      setup = qemu_setup([["19:00.0", 101, 104]])
      expect_qemu_version(setup, "11.1.2")
      expect {
        setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [["1c:00.0", 104]], "system.slice", 0, "ubuntu-noble")
      }.to raise_error RuntimeError, "VMs with InfiniBand need QEMU 11.2 or later, but the host has 11.1.2"
    end

    it "fails for a NIC without its GPU" do
      setup = qemu_setup([["03:00.0", 36, 36], ["13:00.0", 38, 39]])
      pci_devices = [["04:00.0", 36]]
      expect {
        setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], pci_devices, "system.slice", 0, "ubuntu-noble")
      }.to raise_error RuntimeError, "BUG: no GPU for 13:00.0"
    end
  end

  describe "#build_qemu_service with NUMA nodes" do
    let(:vps) { instance_spy(VmPath, serial_log: "/vm/test/serial.log", cloudinit_img: "/vm/test/cloudinit.img") }

    def qemu_setup(numa_nodes, hugepages: true, ib_devices: [])
      setup = vs.class.new("test", hypervisor: "qemu", hugepages: hugepages, ib_devices: ib_devices, numa_nodes: numa_nodes)
      allow(setup).to receive_messages(vp: vps, cpu_vendor: "GenuineIntel", iommufd?: true, allow_iommufd: nil)
      setup
    end

    def unit_lines(text)
      text.gsub("\n", " \\\n").strip
    end

    it "binds the memory of each guest node to its host node, and puts the devices of each behind an expander bridge on that node" do
      setup = qemu_setup([
        {"host_node" => 0, "mem_gib" => 2, "cpus" => [2], "pci_devices" => ["1c:00.0"]},
        {"host_node" => 1, "mem_gib" => 2, "cpus" => [64], "pci_devices" => ["9d:00.0"]},
      ], ib_devices: [["9a:00.0", 214, 217]])
      allow(File).to receive(:read).and_call_original
      expect(File).to receive(:read).with("/sys/devices/system/node/node0/distance").and_return("10 21\n")
      expect(setup).to receive(:_run_command).with("systemctl daemon-reload")
      expect(setup).to receive(:check_qemu_version_for_ib)

      setup.send(:install_systemd_unit, 2, "1:1:1:2", 4, [], [], [["1c:00.0", 104], ["9d:00.0", 217]], "system.slice", 0, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include(unit_lines(<<~QEMU))
          -object thread-context,id=tc0,node-affinity=0
          -object memory-backend-memfd,id=mem0,size=2G,hugetlb=on,hugetlbsize=1G,prealloc=on,share=on,host-nodes=0,policy=bind,prealloc-threads=16,prealloc-context=tc0
          -object thread-context,id=tc1,node-affinity=1
          -object memory-backend-memfd,id=mem1,size=2G,hugetlb=on,hugetlbsize=1G,prealloc=on,share=on,host-nodes=1,policy=bind,prealloc-threads=16,prealloc-context=tc1
          -numa node,nodeid=0,memdev=mem0
          -numa node,nodeid=1,memdev=mem1
          -numa cpu,node-id=0,socket-id=0
          -numa cpu,node-id=1,socket-id=1
          -numa dist,src=0,dst=1,val=21
          -m 4G
        QEMU
        expect(content).to include(unit_lines(<<~QEMU))
          -object iommufd,id=iommufd0
          -device pxb-pcie,id=pxb0,bus_nr=64,numa_node=0,bus=pcie.0
          -device pxb-pcie,id=pxb1,bus_nr=128,numa_node=1,bus=pcie.0
          -device pcie-root-port,id=rp1,slot=1,chassis=1,bus=pxb0,hotplug=off
          -device vfio-pci,host=0000:1c:00.0,bus=rp1,addr=0x0,rombar=0,iommufd=iommufd0
          -device pcie-root-port,id=rp2,slot=2,chassis=2,bus=pxb1,hotplug=off,speed=32,width=16
          -device pcie-upstream-port,id=up2,bus=rp2,speed=32,width=16
          -device pcie-downstream-port,id=dp2-0,slot=0,chassis=102,bus=up2,addr=0x0,hotplug=off,speed=64,width=16
          -device vfio-pci,host=0000:9d:00.0,bus=dp2-0,addr=0x0,rombar=0,iommufd=iommufd0
          -device pcie-downstream-port,id=dp2-1,slot=1,chassis=102,bus=up2,addr=0x1,hotplug=off,speed=64,width=16
          -device vfio-pci,host=0000:9a:00.0,bus=dp2-1,addr=0x0,rombar=0,iommufd=iommufd0
        QEMU
        expect(content).to include("Wants=test-vcpu-pin.service")
      }
      expect(vps).to have_received(:write_vcpu_pin_service).with(<<~SERVICE)
        [Unit]
        Description=Pin the vCPUs of test to their host cpus
        After=test.service
        BindsTo=test.service
        PartOf=test.service
        CollectMode=inactive-or-failed

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        TimeoutStartSec=10min
        ExecStart=#{File.expand_path("../bin/pin-vm-vcpus", __dir__)} test 2,64
      SERVICE
    end

    it "makes a single guest node of the host node of the gpus" do
      setup = qemu_setup([{"host_node" => 1, "mem_gib" => 2, "cpus" => [64, 192], "pci_devices" => ["9d:00.0"]}])
      expect(setup).to receive(:_run_command).with("systemctl daemon-reload")

      setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [["9d:00.0", 217]], "system.slice", 0, "ubuntu-noble")

      expect(vps).to have_received(:write_systemd_service) { |content|
        expect(content).to include(unit_lines(<<~QEMU))
          -object thread-context,id=tc0,node-affinity=1
          -object memory-backend-memfd,id=mem0,size=2G,hugetlb=on,hugetlbsize=1G,prealloc=on,share=on,host-nodes=1,policy=bind,prealloc-threads=16,prealloc-context=tc0
          -numa node,nodeid=0,memdev=mem0
          -numa cpu,node-id=0,socket-id=0
          -m 2G
        QEMU
        expect(content).to include(unit_lines(<<~QEMU))
          -device pxb-pcie,id=pxb0,bus_nr=64,numa_node=0,bus=pcie.0
          -device pcie-root-port,id=rp1,slot=1,chassis=1,bus=pxb0,hotplug=off
        QEMU
        expect(content).not_to include("-numa dist")
      }
    end

    it "fails for guest NUMA nodes without hugepages" do
      setup = qemu_setup([{"host_node" => 1, "mem_gib" => 2, "cpus" => [64, 192], "pci_devices" => ["9d:00.0"]}], hugepages: false)
      expect {
        setup.send(:install_systemd_unit, 2, "1:1:1:2", 2, [], [], [["9d:00.0", 217]], "system.slice", 0, "ubuntu-noble")
      }.to raise_error RuntimeError, "BUG: guest NUMA nodes need hugepages"
    end
  end

  describe "#qemu_smp" do
    it "warns when max_vcpus does not match topology product" do
      expect { vs.send(:qemu_smp, "1:1:1:2", 3) }.to output(/Warning: max_vcpus=3 does not match topology product=2/).to_stderr
    end
  end

  describe "#cpu_vendor" do
    it "strips the output of lscpu vendor id" do
      expect(vs).to receive(:_run_command).with("/usr/bin/lscpu | grep -m1 \"Vendor ID\" | cut -d: -f2").and_return("  AuthenticAMD  \n")
      expect(vs.send(:cpu_vendor)).to eq("AuthenticAMD")
    end
  end

  describe "#interfaces" do
    it "can setup interfaces without multiqueue" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test")
      expect(File).to receive(:exist?).with("/sys/class/net/vethotest").and_return(true, false)
      expect(vs).to receive(:sleep).with(0.1).once

      expect(vs).to receive(:_run_command).with("ip", "netns", "add", "test")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "lo", "up")
      expect(vs).to receive(:gen_mac).and_return("00:00:00:00:00:00").at_least(:once)
      expect(vs).to receive(:_run_command).with("ip", "link", "add", "vethotest", "addr", "00:00:00:00:00:00", "type", "veth", "peer", "name", "vethitest", "addr", "00:00:00:00:00:00", "netns", "test").ordered
      expect(VethGroSetup).to receive(:maybe_enable_vm).with("test").ordered
      nics = [VmSetup::Nic.new(nil, nil, "nctest", nil, "1.1.1.1")]
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "tuntap", "add", "dev", "nctest", "mode", "tap", "user", "test")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "1.1.1.1", "dev", "nctest")
      expect(CsumGuardSetup).to receive(:maybe_attach_vm).with("test", ["nctest"])
      vs.interfaces(nics, false)
    end

    it "can setup interfaces with multiqueue" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test")
      expect(File).to receive(:exist?).with("/sys/class/net/vethotest").and_return(false)

      expect(vs).to receive(:_run_command).with("ip", "netns", "add", "test")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "lo", "up")
      expect(vs).to receive(:gen_mac).and_return("00:00:00:00:00:00").at_least(:once)
      expect(vs).to receive(:_run_command).with("ip", "link", "add", "vethotest", "addr", "00:00:00:00:00:00", "type", "veth", "peer", "name", "vethitest", "addr", "00:00:00:00:00:00", "netns", "test").ordered
      expect(VethGroSetup).to receive(:maybe_enable_vm).with("test").ordered
      nics = [VmSetup::Nic.new(nil, nil, "nctest", nil, "1.1.1.1")]
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "tuntap", "add", "dev", "nctest", "mode", "tap", "user", "test", "multi_queue", "vnet_hdr")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "addr", "replace", "1.1.1.1", "dev", "nctest")
      expect(CsumGuardSetup).to receive(:maybe_attach_vm).with("test", ["nctest"])
      vs.interfaces(nics, true)
    end

    it "fails if network namespace can not be deleted" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test").and_raise(CommandFail.new("", "", "error"))
      expect { vs.interfaces([VmSetup::Nic.new(nil, nil, "nctest", nil, "1.1.1.1")], false) }.to raise_error(CommandFail)
    end

    it "ignores 'No such file or directory' error when deleting netns" do
      expect(vs).to receive(:_run_command).with("ip", "netns", "del", "test").and_raise(
        CommandFail.new("", "", 'Cannot remove namespace file "/var/run/netns/test": No such file or directory'),
      )
      expect(File).to receive(:exist?).with("/sys/class/net/vethotest").and_return(false)
      expect(vs).to receive(:_run_command).with("ip", "netns", "add", "test")
      expect(vs).to receive(:_run_command).with("ip", "-n", "test", "link", "set", "lo", "up")
      expect(vs).to receive(:gen_mac).and_return("00:00:00:00:00:00").at_least(:once)
      expect(vs).to receive(:_run_command).with("ip", "link", "add", "vethotest", "addr", "00:00:00:00:00:00", "type", "veth", "peer", "name", "vethitest", "addr", "00:00:00:00:00:00", "netns", "test").ordered
      expect(VethGroSetup).to receive(:maybe_enable_vm).with("test").ordered
      expect(CsumGuardSetup).to receive(:maybe_attach_vm).with("test", [])
      vs.interfaces([], false)
    end
  end
end

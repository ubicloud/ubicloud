# frozen_string_literal: true

require "google/cloud/compute/v1"

RSpec.describe Prog::Vm::Gcp::Nexus do
  subject(:nx) { described_class.new(st) }

  let(:st) { vm.strand }
  let(:nic) { vm.user_nic }

  let(:project) { Project.create(name: "test-prj") }

  let(:location) {
    Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id,
      display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
  }

  let(:location_credential) {
    LocationCredentialGcp.create_with_id(location,
      project_id: "test-gcp-project",
      service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
      credentials_json: "{}")
  }

  let(:gcp_vpc) {
    vpc = GcpVpc.create(
      project_id: project.id,
      location_id: location.id,
      name: "ubicloud-#{project.ubid}-#{location.ubid}",
      network_self_link: "https://www.googleapis.com/compute/v1/projects/test-gcp-project/global/networks/12345",
    )
    Strand.create_with_id(vpc, prog: "Vnet::Gcp::VpcNexus", label: "wait")
    vpc
  }

  let(:vm) {
    location_credential
    gcp_vpc
    v = Prog::Vm::Nexus.assemble_with_sshable(project.id,
      location_id: location.id, unix_user: "test-user", boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
      name: "testvm", size: "c4a-standard-lssd-8", arch: "arm64").subject
    DB[:private_subnet_gcp_vpc].insert(private_subnet_id: v.user_nic.private_subnet.id, gcp_vpc_id: gcp_vpc.id)
    v
  }

  let(:compute_client) { instance_double(Google::Cloud::Compute::V1::Instances::Rest::Client) }
  let(:nfp_client) { instance_double(Google::Cloud::Compute::V1::NetworkFirewallPolicies::Rest::Client) }
  let(:zone_ops_client) { instance_double(Google::Cloud::Compute::V1::ZoneOperations::Rest::Client) }

  def ensure_nic_gcp_resource(nic, **overrides)
    return if NicGcpResource[nic.id]
    ps = nic.private_subnet
    NicGcpResource.create_with_id(
      nic.id,
      vpc_name: ps.gcp_vpc.name,
      subnet_name: "ubicloud-#{ps.ubid}",
      **overrides,
    )
  end

  def create_runner_for(vm)
    installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: vm.project_id)
    runner = GithubRunner.create(label: "ubicloud-premium-8", repository_name: "ubicloud/test", installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id)
    Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait_vm")
    runner
  end

  def ensure_vm_gcp_resource(vm, suffix)
    return if VmGcpResource[vm.id]
    VmGcpResource.create_with_id(vm,
      location_az_id: LocationAz[location_id: vm.location_id, az: suffix].id)
  end

  def add_management_nic(static_ip: "35.212.0.9")
    service_project = Project.create(name: "pg-service")
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
    mgmt_ps = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, location_id: location.id,
      project_id: service_project.id, net6: "fd1b:9793:dcef:cd0e::/64", net4: "100.64.0.0/20", state: "waiting")
    Strand.create_with_id(mgmt_ps, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
    mgmt_nic = Prog::Vnet::NicNexus.assemble(mgmt_ps.id, name: "testvm-mgmt-nic", is_management: true).subject
    mgmt_nic.update(vm_id: vm.id)
    mgmt_nic.strand.update(label: "wait")
    NicGcpResource.create_with_id(mgmt_nic, vpc_name: "ubicloud-vpc-#{mgmt_ps.ubid}", subnet_name: "ubicloud-#{mgmt_ps.ubid}", static_ip:)
    mgmt_nic
  end

  before do
    allow(nx.send(:credential)).to receive_messages(
      compute_client:,
      network_firewall_policies_client: nfp_client,
      zone_operations_client: zone_ops_client,
    )
    %w[a b c].freeze.each do |suffix|
      LocationAz.create(location_id: location.id, az: suffix)
    end
  end

  describe ".assemble" do
    context "with a separate management NIC" do
      let(:service_project) { Project.create(name: "pg-service") }

      before { allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id) }

      def assemble_dual_nic_vm
        location_credential
        gcp_vpc
        Prog::Vm::Nexus.assemble_with_sshable(project.id,
          location_id: location.id, unix_user: "test-user", boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
          name: "dualnicvm", size: "c4a-standard-lssd-8", arch: "arm64", use_separate_management_nic: true).subject
      end

      it "puts the management NIC in the location's management subnet" do
        mgmt_ps = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, location_id: location.id,
          project_id: service_project.id, net6: "fd1b:9793:dcef:cd0e::/64", net4: "100.64.0.0/20", state: "waiting")

        dual_nic_vm = assemble_dual_nic_vm

        expect(dual_nic_vm.management_nic.private_subnet_id).to eq(mgmt_ps.id)
        expect(dual_nic_vm.management_nic.name).to eq("dualnicvm-mgmt-nic")
        expect(dual_nic_vm.management_nic.private_ipv4.netmask.prefix_len).to eq(32)
        expect(dual_nic_vm.user_nic.private_subnet_id).not_to eq(mgmt_ps.id)
      end

      it "fails when the location has no management subnet" do
        expect { assemble_dual_nic_vm }.to raise_error(RuntimeError, "No GCP management subnet in gcp-us-central1")
      end
    end

    it "creates storage volumes for gcp location" do
      expect(vm.vm_storage_volumes.count).to eq(1)
      expect(vm.vm_storage_volumes.first.boot).to be true
    end

    it "creates strand with Vm::Gcp::Nexus prog" do
      expect(vm.strand.prog).to eq("Vm::Gcp::Nexus")
    end

    it "creates no extra volumes for zero-size non-boot volumes" do
      location_credential
      gcp_vpc
      v = Prog::Vm::Nexus.assemble_with_sshable(project.id,
        location_id: location.id, unix_user: "test-user",
        boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
        name: "testvm-zero", size: "c4a-standard-lssd-8", arch: "arm64",
        storage_volumes: [{size_gib: 375}, {size_gib: 0}]).subject
      expect(v.vm_storage_volumes.count).to eq(1)
      expect(v.vm_storage_volumes.first.boot).to be true
    end

    it "rejects attaching a VM to a grandfathered GCP subnet with more than 9 firewalls" do
      location_credential
      gcp_vpc
      subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "grandfathered",
        location_id: location.id).subject
      9.times do |i|
        Firewall.create(name: "over-cap-fw-#{i}", description: "d",
          location_id: location.id, project_id: project.id)
          .associate_with_private_subnet(subnet, apply_firewalls: false)
      end
      expect(subnet.reload.firewalls.count).to be > 9
      expect {
        Prog::Vm::Nexus.assemble_with_sshable(project.id,
          location_id: location.id, unix_user: "test-user",
          boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
          name: "testvm-overcap", size: "c4a-standard-lssd-8", arch: "arm64",
          private_subnet_id: subnet.id).subject
      }.to raise_error(Validation::ValidationFailed) { |e|
        expect(e.details[:firewall]).to include("more than 9 firewalls")
      }
    end

    it "lets a VM join the GitHub runner subnet without checking the firewall cap" do
      location_credential
      gcp_vpc
      expect(Config).to receive(:github_runner_service_project_id).and_return(project.id).at_least(:once)
      subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME,
        location_id: location.id).subject
      9.times do |i|
        Firewall.create(name: "runner-fw-#{i}", description: "d",
          location_id: location.id, project_id: project.id)
          .associate_with_private_subnet(subnet, apply_firewalls: false)
      end
      expect(subnet.reload.firewalls.count).to be > 9
      v = Prog::Vm::Nexus.assemble_with_sshable(project.id,
        location_id: location.id, unix_user: "test-user",
        boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
        name: "testvm-runner", size: "c4a-standard-lssd-8", arch: "arm64",
        private_subnet_id: subnet.id).subject
      expect(v.nics.map(&:private_subnet_id)).to eq([subnet.id])
    end

    # Lock-ordering and race behavior is covered by the real two-connection
    # concurrency specs in spec/model/firewall_concurrency_spec.rb. No smoke-
    # test stand-in here. It would only have been testable by mocking lock!,
    # and the prog re-fetches the subnet so the test's instance wouldn't be
    # the one we'd stub anyway.
  end

  describe "#before_destroy" do
    it "finalizes active billing records" do
      br = BillingRecord.create(
        project_id: project.id,
        resource_id: vm.id,
        resource_name: vm.name,
        billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name)["id"],
        amount: vm.vcpus,
      )

      expect { nx.before_destroy }
        .to change { br.reload.span.unbounded_end? }.from(true).to(false)
    end

    it "completes without billing records" do
      expect(vm.active_billing_records).to be_empty
      expect { nx.before_destroy }.not_to change { vm.reload.active_billing_records.count }
    end
  end

  describe "#start" do
    before do
      nic.private_subnet.strand.update(label: "wait")
    end

    it "naps if private subnet is not in wait state" do
      nic.strand.update(label: "wait")
      nic.private_subnet.strand.update(label: "create_subnet")
      expect { nx.start }.to nap(5)
    end

    it "naps if vm nics are not in wait state" do
      nic.strand.update(label: "start")
      expect { nx.start }.to nap(1)
    end

    it "naps for the stashed retry_zone_delay and clears it" do
      refresh_frame(nx, new_values: {"retry_zone_delay" => 5 * 60})
      expect { nx.start }.to nap(5 * 60)
      expect(st.stack.first["retry_zone_delay"]).to be_nil
    end

    it "creates a GCE instance without tags and hops to wait_create_op" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})

      expect(Config).to receive(:provider_resource_tag_value).and_return("555666777")
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-12345")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:project]).to eq("test-gcp-project")
        expect(args[:zone]).to eq("us-central1-a")
        expect(args[:instance_resource]).to be_a(Google::Cloud::Compute::V1::Instance)
        expect(args[:instance_resource].name).to eq("testvm")
        # Boot-disk-only VM: plain machine type, no -lssd variant
        expect(args[:instance_resource].machine_type).to end_with("machineTypes/c4a-standard-8")

        expect(args[:instance_resource].tags).to be_nil
        expect(args[:instance_resource].params).to be_nil
        expect(args[:instance_resource].labels.to_h).to eq("ubicloud" => "555666777")

        ni = args[:instance_resource].network_interfaces.first
        expect(ni.network).to eq("projects/test-gcp-project/global/networks/ubicloud-#{project.ubid}-#{location.ubid}")
        expect(ni.subnetwork).to include("subnetworks/ubicloud-")
        expect(ni.network_i_p).to eq(vm.user_nic.private_ipv4.network.to_s)
        expect(ni.stack_type).to eq("IPV4_IPV6")
        expect(ni.ipv6_access_configs.first.name).to eq("External IPv6")
        expect(ni.ipv6_access_configs.first.type).to eq("DIRECT_IPV6")
        expect(args[:instance_resource].network_interfaces.size).to eq(1)
        user_data = args[:instance_resource].metadata.items.find { it.key == "user-data" }.value
        expect(YAML.safe_load(user_data.delete_prefix("#cloud-config\n"))).not_to have_key("runcmd")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
      expect(st.stack.first.dig("create_vm", "name")).to eq("op-12345")
    end

    it "creates a dual-NIC instance with only the management NIC as nic0" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic, static_ip: "35.192.0.1")
      mgmt_nic = add_management_nic
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})

      expect(compute_client).to receive(:insert) do |args|
        nis = args[:instance_resource].network_interfaces.to_a
        expect(nis.size).to eq(1)
        mgmt_ni = nis.first
        expect(mgmt_ni.network).to eq("projects/test-gcp-project/global/networks/ubicloud-vpc-#{mgmt_nic.private_subnet.ubid}")
        expect(mgmt_ni.subnetwork).to eq("projects/test-gcp-project/regions/us-central1/subnetworks/ubicloud-#{mgmt_nic.private_subnet.ubid}")
        expect(mgmt_ni.network_i_p).to eq(mgmt_nic.private_ipv4.network.to_s)
        expect(mgmt_ni.stack_type).to eq("IPV4_ONLY")
        expect(mgmt_ni.access_configs.map { [it.nat_i_p, it.network_tier] }).to eq([["35.212.0.9", "STANDARD"]])
        expect(mgmt_ni.ipv6_access_configs).to be_empty
        expect(mgmt_ni.parent_nic_name).to eq("")
        expect(mgmt_ni.vlan).to eq(0)

        user_data = args[:instance_resource].metadata.items.find { it.key == "user-data" }.value
        expect(YAML.safe_load(user_data.delete_prefix("#cloud-config\n"))).not_to have_key("runcmd")
        instance_double(Gapic::GenericLRO::Operation, name: "op-dual")
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "gives nic0 an external IPv6 address and no IPv4 NAT when the management NIC has no static IPv4" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic, static_ip: "35.192.0.1")
      add_management_nic(static_ip: nil)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})

      expect(compute_client).to receive(:insert) do |args|
        nis = args[:instance_resource].network_interfaces.to_a
        expect(nis.size).to eq(1)
        expect(nis.first.stack_type).to eq("IPV4_IPV6")
        expect(nis.first.access_configs).to be_empty
        expect(nis.first.ipv6_access_configs.map { [it.type, it.network_tier] }).to eq([["DIRECT_IPV6", "PREMIUM"]])
        instance_double(Gapic::GenericLRO::Operation, name: "op-dual-ipv6")
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "naps until the management NIC and its subnet are ready" do
      nic.strand.update(label: "wait")
      mgmt_nic = add_management_nic
      mgmt_nic.strand.update(label: "start")
      expect { nx.start }.to nap(1)

      mgmt_nic.strand.update(label: "wait")
      mgmt_nic.private_subnet.strand.update(label: "create_subnet")
      expect { described_class.new(st).start }.to nap(5)
    end

    it "selects a zone suffix and persists it in VM strand frame" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-zone")
      expect(compute_client).to receive(:insert).and_return(op)

      expect { nx.start }.to hop("wait_create_op")
      expect(st.stack.first["gcp_zone_suffix"]).to match(/\A[abc]\z/)
    end

    it "excludes zones from unsupported_azs on initial zone selection" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"unsupported_azs" => ["a", "b"]})

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-zone")
      expect(compute_client).to receive(:insert).and_return(op)

      expect { nx.start }.to hop("wait_create_op")
      expect(st.stack.first["gcp_zone_suffix"]).to eq("c")
    end

    it "preserves existing gcp_zone_suffix on re-entry (retry case)" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c"})

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-zone")
      expect(compute_client).to receive(:insert).and_return(op)

      expect { nx.start }.to hop("wait_create_op")
      expect(st.stack.first["gcp_zone_suffix"]).to eq("c")
    end

    it "uses reserved static IP from NicGcpResource in AccessConfig" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic, static_ip: "35.192.0.99")

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-static")
      expect(compute_client).to receive(:insert) do |args|
        ac = args[:instance_resource].network_interfaces.first.access_configs.first
        expect(ac.nat_i_p).to eq("35.192.0.99")
        expect(ac.network_tier).to eq("PREMIUM")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "binds the subnet and firewall tags at creation for a VM in the GitHub runner subnet" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      ps = nic.private_subnet
      ps.update(name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME)
      expect(Config).to receive(:github_runner_service_project_id).and_return(project.id).twice
      fw = ps.firewalls.first

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-runner-tags")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:instance_resource].params.resource_manager_tags.to_h).to eq(
          "test-gcp-project/ubicloud-fw-#{fw.ubid}" => "active",
          "test-gcp-project/ubicloud-subnet-#{ps.ubid}" => "active",
        )
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "keeps the ephemeral IPv4 of a VM in the GitHub runner subnet in the Standard tier" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      nic.private_subnet.update(name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME)
      expect(Config).to receive(:github_runner_service_project_id).and_return(project.id).twice

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-runner-tier")
      expect(compute_client).to receive(:insert) do |args|
        ac = args[:instance_resource].network_interfaces.first.access_configs.first
        expect(ac.has_nat_i_p?).to be false
        expect(ac.network_tier).to eq("STANDARD")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "pins the Hyperdisk Balanced boot disk of a GitHub runner VM at the free baseline" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
      create_runner_for(vm)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-runner-disk")
      expect(compute_client).to receive(:insert) do |args|
        params = args[:instance_resource].disks.first.initialize_params
        expect(params.disk_type).to eq("zones/us-central1-a/diskTypes/hyperdisk-balanced")
        expect(params.provisioned_iops).to eq(3000)
        expect(params.provisioned_throughput).to eq(140)
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "leaves the boot disk provisioning to GCE for a VM that is not a runner" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-plain-disk")
      expect(compute_client).to receive(:insert) do |args|
        params = args[:instance_resource].disks.first.initialize_params
        expect(params.has_disk_type?).to be false
        expect(params.has_provisioned_iops?).to be false
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "boots a z4d VM from Hyperdisk Balanced and terminates one too large to live migrate" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      nx.vm.update(family: "z4d-highmem-highlssd", vcpus: 192)
      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 84000, disk_index: 1)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-z4d")
      expect(compute_client).to receive(:insert) do |args|
        instance = args[:instance_resource]
        expect(instance.machine_type).to end_with("machineTypes/z4d-highmem-192-highlssd")
        expect(instance.scheduling.on_host_maintenance).to eq("TERMINATE")
        expect(instance.disks.length).to eq(1)
        params = instance.disks[0].initialize_params
        expect(params.disk_type).to end_with("diskTypes/hyperdisk-balanced")
        expect(params.has_provisioned_iops?).to be false
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "leaves the private IPv4 to GCE when the NIC has none" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      nic.update(private_ipv4: nil)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-gce-ip")
      expect(compute_client).to receive(:insert) do |args|
        ni = args[:instance_resource].network_interfaces.first
        expect(ni.has_network_i_p?).to be false
        expect(ni.subnetwork).to include("subnetworks/ubicloud-")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "leaves the AccessConfig NAT IP unset for an ephemeral address without a static IP" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-ephemeral")
      expect(compute_client).to receive(:insert) do |args|
        ac = args[:instance_resource].network_interfaces.first.access_configs.first
        expect(ac.has_nat_i_p?).to be false
        expect(ac.network_tier).to eq("PREMIUM")
        expect(Google::Cloud::Compute::V1::AccessConfig.encode_json(ac)).not_to include("natIP")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "uses network config from NicGcpResource" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-net")
      expect(compute_client).to receive(:insert) do |args|
        ni = args[:instance_resource].network_interfaces.first
        ps = nic.private_subnet
        expect(ni.network).to include(ps.gcp_vpc.name)
        expect(ni.subnetwork).to include("ubicloud-#{ps.ubid}")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    {
      "ResourceExhaustedError" => [Google::Cloud::ResourceExhaustedError.new("zone capacity"), 5],
      "UnavailableError" => [Google::Cloud::UnavailableError.new("service unavailable"), 5],
      "InvalidArgumentError for missing machine type" => [Google::Cloud::InvalidArgumentError.new("Machine type with name 'c4a-standard-8-lssd' does not exist in zone 'us-central1-b'."), 0],
    }.each do |label, (error, delay)|
      it "retries in a different zone on #{label} after #{delay} seconds" do
        nic.strand.update(label: "wait")
        ensure_nic_gcp_resource(nic)
        expect(compute_client).to receive(:insert).and_raise(error)
        expect(Clog).to receive(:emit).with("GCE zone retry", anything).and_call_original

        expect { nx.start }.to nap(delay)
        stack = st.stack.first
        expect(stack["exclude_zones"]).to be_a(Array)
        expect(stack["exclude_zones"].length).to eq(1)
        expect(stack["gcp_zone_suffix"]).not_to eq(stack["exclude_zones"].first)
      end
    end

    it "re-raises InvalidArgumentError when not about missing machine type" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      expect(compute_client).to receive(:insert).and_raise(
        Google::Cloud::InvalidArgumentError.new("Invalid disk size"),
      )

      expect { nx.start }.to raise_error(Google::Cloud::InvalidArgumentError, /Invalid disk size/)
    end

    it "resets exclusions and naps for 5 minutes when all zones are exhausted" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"]})
      ensure_vm_gcp_resource(vm, "c")

      expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
      expect(Clog).to receive(:emit).with("GCE zone retry exhausted, resetting exclusions", anything).and_call_original

      expect { nx.start }.to nap(5 * 60)
      stack = st.stack.first
      expect(stack["exclude_zones"]).to eq([])
    end

    describe "for a GitHub runner VM" do
      let(:runner) { create_runner_for(vm) }

      before do
        nic.strand.update(label: "wait")
        ensure_nic_gcp_resource(nic)
        ensure_vm_gcp_resource(vm, "c")
        runner
      end

      it "moves to the next alternative family with a fresh zone sweep when all zones are exhausted" do
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"], "alternative_families" => ["c4a-highmem-lssd"]})
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
        expect(Clog).to receive(:emit).with("GCE runner zones exhausted", {gcp_runner_zones_exhausted: {vm: vm.ubid, family: "c4a-standard-lssd", next_family: "c4a-highmem-lssd", error: "zone capacity"}}).and_call_original

        expect { nx.start }.to nap(5)
        expect(vm.reload.family).to eq("c4a-highmem-lssd")
        expect(st.stack.first["exclude_zones"]).to eq([])
      end

      it "provisions a spare runner and destroys this one when no family is left" do
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"], "alternative_families" => ["c4a-standard-lssd"]})
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))

        expect { nx.start }.to hop("wait_runner_destroy")
          .and change { GithubRunner.where(installation_id: runner.installation_id).count }.from(1).to(2)
        expect(runner.reload.destroy_set?).to be true
        expect(runner.spare_runner_provisioned_set?).to be true
        spare = GithubRunner.where(installation_id: runner.installation_id).exclude(id: runner.id).first
        expect(spare.spill_over_set?).to be false
        expect(vm.reload.family).to eq("c4a-standard-lssd")
      end

      it "still destroys this runner when its spare was already provisioned" do
        runner.incr_spare_runner_provisioned
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"], "alternative_families" => []})
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))

        expect { nx.start }.to hop("wait_runner_destroy")
          .and not_change { GithubRunner.where(installation_id: runner.installation_id).count }
        expect(runner.reload.destroy_set?).to be true
      end

      it "replaces the runner when the frame has no alternative families" do
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"], "alternative_families" => nil})
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))

        expect { nx.start }.to hop("wait_runner_destroy")
        expect(runner.reload.destroy_set?).to be true
      end
    end

    describe "for a family GCE does not offer in every zone" do
      let(:location) {
        Location.create(name: "gcp-europe-west3", provider: "gcp", project_id: project.id,
          display_name: "gcp-europe-west3", ui_name: "GCP Europe West 3", visible: true)
      }

      let(:vm) {
        location_credential
        gcp_vpc
        v = Prog::Vm::Nexus.assemble_with_sshable(project.id,
          location_id: location.id, unix_user: "test-user", boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
          name: "testvm", size: "n4d-standard-8", arch: "x64").subject
        DB[:private_subnet_gcp_vpc].insert(private_subnet_id: v.user_nic.private_subnet.id, gcp_vpc_id: gcp_vpc.id)
        v
      }

      before do
        nic.strand.update(label: "wait")
        ensure_nic_gcp_resource(nic)
      end

      it "picks its first zone among the zones offering the family" do
        expect(nx.send(:family_az_suffixes)).to eq(%w[a b])
        refresh_frame(nx, new_values: {"exclude_zones" => ["a"]})
        op = instance_double(Gapic::GenericLRO::Operation, name: "op-zone")
        expect(compute_client).to receive(:insert) do |args|
          expect(args[:zone]).to eq("europe-west3-b")
          op
        end

        expect { nx.start }.to hop("wait_create_op")
        expect(st.stack.first["gcp_zone_suffix"]).to eq("b")
      end

      it "retries only the zones offering the family" do
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
        ensure_vm_gcp_resource(vm, "a")
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
        expect(Clog).to receive(:emit).with("GCE zone retry", {zone_retry: {failed_zone: "europe-west3-a", excluded: ["a"], remaining: ["b"], error: "zone capacity"}}).and_call_original

        expect { nx.start }.to nap(5)
        expect(st.stack.first["gcp_zone_suffix"]).to eq("b")
      end

      it "moves a runner to the next family, with every zone, once the zones offering its family are exhausted" do
        create_runner_for(vm)
        refresh_frame(nx, new_values: {"gcp_zone_suffix" => "b", "exclude_zones" => ["a"], "alternative_families" => ["c4-standard-lssd"]})
        ensure_vm_gcp_resource(vm, "b")
        expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
        expect(Clog).to receive(:emit).with("GCE runner zones exhausted", {gcp_runner_zones_exhausted: {vm: vm.ubid, family: "n4d-standard", next_family: "c4-standard-lssd", error: "zone capacity"}}).and_call_original

        expect { nx.start }.to nap(5)
        expect(vm.reload.family).to eq("c4-standard-lssd")
        expect(st.stack.first["exclude_zones"]).to eq([])
        expect(nx.send(:family_az_suffixes)).to eq(%w[a b c])
      end
    end

    it "excludes failed zones on successive retries" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "b", "exclude_zones" => ["a"]})
      ensure_vm_gcp_resource(vm, "b")

      expect(compute_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
      expect(Clog).to receive(:emit).with("GCE zone retry", anything).and_call_original

      expect { nx.start }.to nap(5)
      stack = st.stack.first
      expect(stack["exclude_zones"]).to eq(["a", "b"])
      expect(stack["gcp_zone_suffix"]).to eq("c")
    end

    it "attaches only the boot disk when no non-boot volumes exist" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-boot-only")
      expect(compute_client).to receive(:insert) do |args|
        disks = args[:instance_resource].disks
        expect(disks.length).to eq(1)
        expect(disks[0].boot).to be true
        expect(disks[0].initialize_params.source_image).to eq(vm.boot_image)
        expect(disks[0].initialize_params.has_disk_type?).to be false
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "declares only the boot disk even when non-boot volumes exist" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 1500, disk_index: 1)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-lssd-1")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:instance_resource].machine_type).to end_with("machineTypes/c4a-standard-8-lssd")
        # GCE attaches the machine type's bundled local SSDs itself.
        disks = args[:instance_resource].disks
        expect(disks.length).to eq(1)
        expect(disks[0].boot).to be true
        expect(disks.map(&:type)).not_to include("SCRATCH")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "attaches the local SSDs itself for a family without an -lssd machine type" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      nx.vm.update(family: "n2d-highmem", vcpus: 8)
      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 1500, disk_index: 1)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-n2d")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:instance_resource].machine_type).to end_with("machineTypes/n2d-highmem-8")
        disks = args[:instance_resource].disks
        expect(disks.length).to eq(5)
        expect(disks[0].boot).to be true
        expect(disks[1..].map(&:type).uniq).to eq(["SCRATCH"])
        expect(disks[1..].map(&:interface).uniq).to eq(["NVME"])
        expect(disks[1..].map { it.initialize_params.disk_type }.uniq).to eq(["zones/us-central1-#{nx.send(:gcp_zone_suffix)}/diskTypes/local-ssd"])
        expect(disks[0].initialize_params.disk_type).to end_with("/diskTypes/pd-balanced")
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "attaches no local SSD to a family without an -lssd machine type when only a boot volume exists" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      nx.vm.update(family: "n2d-highmem", vcpus: 8)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-n2d-boot")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:instance_resource].machine_type).to end_with("machineTypes/n2d-highmem-8")
        expect(args[:instance_resource].disks.length).to eq(1)
        op
      end

      expect { nx.start }.to hop("wait_create_op")
    end

    it "hops to wait_instance_created when instance already exists" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      expect(compute_client).to receive(:insert).and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect { nx.start }.to hop("wait_instance_created")
    end

    it "hands the account and SSH keys to cloud-init as user-data" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      captured = nil
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-ssh")
      expect(compute_client).to receive(:insert) do |args|
        captured = args[:instance_resource].metadata
        op
      end

      expect { nx.start }.to hop("wait_create_op")

      expect(captured.items.map(&:key)).to eq(["user-data"])
      user_data = captured.items.find { |i| i.key == "user-data" }.value

      expect(user_data).to start_with("#cloud-config\n")
      parsed = YAML.safe_load(user_data)
      account = parsed["users"].last
      expect(parsed["users"].first).to eq("default")
      expect(account["name"]).to eq(vm.unix_user)
      expect(account["groups"]).to eq("sudo")
      expect(account["sudo"]).to eq("ALL=(ALL:ALL) NOPASSWD:ALL")
      expect(account["shell"]).to eq("/bin/bash")
      expect(account["ssh_authorized_keys"]).to eq(vm.sshable.keys.map(&:public_key))
    end

    it "adds the project's operator SSH keys to the account" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      project.set_ff_vm_public_ssh_keys(["operator_ssh_key"])

      captured = nil
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-ssh-operator")
      expect(compute_client).to receive(:insert) do |args|
        captured = args[:instance_resource].metadata.items.find { |i| i.key == "user-data" }.value
        op
      end

      expect { nx.start }.to hop("wait_create_op")

      expect(YAML.safe_load(captured)["users"].last["ssh_authorized_keys"])
        .to eq(vm.sshable.keys.map(&:public_key) + ["operator_ssh_key"])
    end

    it "round-trips SSH keys through YAML without shell quoting" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      captured = nil
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-ssh-quote")
      expect(compute_client).to receive(:insert) do |args|
        captured = args[:instance_resource].metadata.items.find { |i| i.key == "user-data" }.value
        op
      end

      expect { nx.start }.to hop("wait_create_op")

      expect(captured).not_to include("base64 -d")
      expect(captured).not_to include("$custom_user")
      expect(captured).not_to include('#{')
      expect(YAML.safe_load(captured)["users"].last["ssh_authorized_keys"])
        .to eq(vm.sshable.keys.map(&:public_key))
    end

    it "asks cloud-init for a swap file when swap_size_bytes is set" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"swap_size_bytes" => 4294963200})

      captured = nil
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-swap")
      expect(compute_client).to receive(:insert) do |args|
        captured = args[:instance_resource].metadata.items.find { |i| i.key == "user-data" }.value
        op
      end

      expect { nx.start }.to hop("wait_create_op")
      expect(YAML.safe_load(captured)["swap"]).to eq("filename" => "/swapfile", "size" => 4294963200)
    end

    it "leaves swap out of user-data when swap_size_bytes is nil" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      expect(st.stack.first.fetch("swap_size_bytes")).to be_nil

      captured = nil
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-noswap")
      expect(compute_client).to receive(:insert) do |args|
        captured = args[:instance_resource].metadata.items.find { |i| i.key == "user-data" }.value
        op
      end

      expect { nx.start }.to hop("wait_create_op")
      expect(YAML.safe_load(captured).keys).to eq(["users"])
    end

    it "creates a VmGcpResource row matching the chosen zone on first entry" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-vmgcp")
      expect(compute_client).to receive(:insert).and_return(op)

      expect { nx.start }.to hop("wait_create_op")
      suffix = st.stack.first["gcp_zone_suffix"]
      resource = VmGcpResource[vm.id]
      expect(resource).not_to be_nil
      expect(resource.location_az).to eq(LocationAz[location_id: location.id, az: suffix])
    end

    it "skips re-creating VmGcpResource if one already exists at first entry" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      pre_existing = VmGcpResource.create_with_id(vm,
        location_az_id: LocationAz[location_id: location.id, az: "a"].id)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-preexist")
      expect(compute_client).to receive(:insert).and_return(op)

      expect { nx.start }.to hop("wait_create_op")
      expect(VmGcpResource.where(id: vm.id).count).to eq(1)
      expect(VmGcpResource[vm.id]).to eq(pre_existing)
    end

    it "updates the VmGcpResource row on zone-capacity retry" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
      ensure_vm_gcp_resource(vm, "a")

      expect(compute_client).to receive(:insert)
        .and_raise(Google::Cloud::ResourceExhaustedError.new("zone capacity"))
      expect(Clog).to receive(:emit).with("GCE zone retry", anything).and_call_original

      expect { nx.start }.to nap(5)
      new_suffix = st.stack.first["gcp_zone_suffix"]
      expect(new_suffix).not_to eq("a")
      expect(VmGcpResource[vm.id].location_az.az).to eq(new_suffix)
    end

    it "does not touch IAM or attach a service account when gcp_postgres_iam_access is disabled" do
      nic.strand.update(label: "wait")
      ensure_nic_gcp_resource(nic)
      expect(nx.send(:credential)).not_to receive(:iam_client)

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-no-sa")
      expect(compute_client).to receive(:insert) do |args|
        expect(args[:instance_resource].service_accounts).to be_empty
        op
      end

      expect { nx.start }.to hop("wait_create_op")
      expect(VmGcpResource[vm.id].service_account_email).to be_nil
    end

    describe "with gcp_postgres_iam_access enabled" do
      let(:iam_client) { instance_double(Google::Apis::IamV1::IamService) }
      let(:sa_email) { "vm-#{vm.ubid}@test-gcp-project.iam.gserviceaccount.com" }
      let(:sa_name) { "projects/test-gcp-project/serviceAccounts/#{sa_email}" }
      let(:service_account) { instance_double(Google::Apis::IamV1::ServiceAccount, name: sa_name, email: sa_email) }
      let(:target_member) { "serviceAccount:test@test-gcp-project.iam.gserviceaccount.com" }

      before do
        allow(Config).to receive(:gcp_postgres_iam_access).and_return(true)
        allow(nx.send(:credential)).to receive(:iam_client).and_return(iam_client)
        nic.strand.update(label: "wait")
        ensure_nic_gcp_resource(nic)
      end

      def expect_policy_grant(policy)
        expect(iam_client).to receive(:get_project_service_account_iam_policy).with(sa_name).and_return(policy)
        expect(iam_client).to receive(:set_service_account_iam_policy).with(
          sa_name,
          an_instance_of(Google::Apis::IamV1::SetIamPolicyRequest),
        ) do |_, req|
          yield req.policy
        end
      end

      it "creates no service account for a GitHub runner VM" do
        create_runner_for(vm)
        expect(iam_client).not_to receive(:get_project_service_account)

        op = instance_double(Gapic::GenericLRO::Operation, name: "op-runner")
        expect(compute_client).to receive(:insert) do |args|
          expect(args[:instance_resource].service_accounts).to be_empty
          op
        end

        expect { nx.start }.to hop("wait_create_op")
        expect(VmGcpResource[vm.id].service_account_email).to be_nil
      end

      it "creates the service account when missing, grants actAs, and attaches it to the instance" do
        expect(iam_client).to receive(:get_project_service_account)
          .with("projects/test-gcp-project/serviceAccounts/#{sa_email}")
          .and_raise(Google::Apis::ClientError.new("Not Found", status_code: 404))
        # Once for the instance label, once for the service account description.
        expect(Config).to receive(:provider_resource_tag_value).twice.and_return("4242")
        expect(iam_client).to receive(:create_service_account).with(
          "projects/test-gcp-project",
          an_instance_of(Google::Apis::IamV1::CreateServiceAccountRequest),
        ) do |_, req|
          expect(req.account_id).to eq("vm-#{vm.ubid}")
          expect(req.service_account.display_name).to eq("VM #{vm.ubid}")
          expect(req.service_account.description).to include("[Ubicloud=4242]")
          service_account
        end
        expect(Clog).to receive(:emit).with("GCP service account created", hash_including(gcp_service_account_created: sa_email)).and_call_original

        # Fresh service accounts return a Policy with bindings unset (nil),
        # not an empty array. Exercise that path so the || [] fallback is tested.
        expect_policy_grant(Google::Apis::IamV1::Policy.new) do |policy|
          binding = policy.bindings.find { it.role == "roles/iam.serviceAccountUser" }
          expect(binding.members).to eq([target_member])
        end

        op = instance_double(Gapic::GenericLRO::Operation, name: "op-sa-create")
        expect(compute_client).to receive(:insert) do |args|
          sas = args[:instance_resource].service_accounts
          expect(sas.map(&:email)).to eq([sa_email])
          expect(sas.first.scopes.to_a).to eq(["https://www.googleapis.com/auth/cloud-platform"])
          op
        end

        expect { nx.start }.to hop("wait_create_op")
        expect(VmGcpResource[vm.id].service_account_email).to eq(sa_email)
      end

      it "reuses an existing service account and skips the policy write when the grant is already present" do
        expect(iam_client).to receive(:get_project_service_account).and_return(service_account)
        expect(iam_client).not_to receive(:create_service_account)
        expect(Clog).to receive(:emit).with("GCP service account created", hash_including(gcp_service_account_created: sa_email)).and_call_original

        existing = Google::Apis::IamV1::Policy.new(bindings: [
          Google::Apis::IamV1::Binding.new(role: "roles/iam.serviceAccountUser", members: [target_member]),
        ])
        expect(iam_client).to receive(:get_project_service_account_iam_policy).with(sa_name).and_return(existing)
        expect(iam_client).not_to receive(:set_service_account_iam_policy)

        op = instance_double(Gapic::GenericLRO::Operation, name: "op-sa-reuse")
        expect(compute_client).to receive(:insert).and_return(op)

        expect { nx.start }.to hop("wait_create_op")
        expect(VmGcpResource[vm.id].service_account_email).to eq(sa_email)
      end

      it "does not record the email when the service account cannot be created" do
        expect(iam_client).to receive(:get_project_service_account).and_raise(
          Google::Apis::ClientError.new("Not Found", status_code: 404),
        )
        expect(iam_client).to receive(:create_service_account).and_raise(
          Google::Apis::ClientError.new("Quota exceeded", status_code: 429),
        )

        expect { nx.start }.to raise_error(Google::Apis::ClientError, /Quota exceeded/)
        expect(VmGcpResource[vm.id].service_account_email).to be_nil
      end

      it "appends the member to an existing binding that lacks it" do
        expect(iam_client).to receive(:get_project_service_account).and_return(service_account)

        existing = Google::Apis::IamV1::Policy.new(bindings: [
          Google::Apis::IamV1::Binding.new(role: "roles/iam.serviceAccountUser", members: ["serviceAccount:other@example.com"]),
        ])
        expect_policy_grant(existing) do |policy|
          expect(policy.bindings.first.members).to eq(["serviceAccount:other@example.com", target_member])
        end

        op = instance_double(Gapic::GenericLRO::Operation, name: "op-sa-append")
        expect(compute_client).to receive(:insert).and_return(op)

        expect { nx.start }.to hop("wait_create_op")
      end

      it "re-raises non-404 errors from get_project_service_account" do
        expect(iam_client).to receive(:get_project_service_account).and_raise(
          Google::Apis::ClientError.new("Forbidden", status_code: 403),
        )
        expect(iam_client).not_to receive(:create_service_account)
        expect(compute_client).not_to receive(:insert)

        expect { nx.start }.to raise_error(Google::Apis::ClientError, /Forbidden/)
      end

      context "when the service account is provisioned but insert fails" do
        before do
          expect(iam_client).to receive(:get_project_service_account).and_return(service_account)
          expect_policy_grant(Google::Apis::IamV1::Policy.new) { nil }
        end

        it "naps on InvalidArgumentError mentioning the service account email" do
          expect(compute_client).to receive(:insert).and_raise(
            Google::Cloud::InvalidArgumentError.new("The service account #{sa_email} is invalid"),
          )
          expect { nx.start }.to nap(10)
        end

        it "still retries in a different zone on InvalidArgumentError for missing machine type" do
          expect(compute_client).to receive(:insert).and_raise(
            Google::Cloud::InvalidArgumentError.new("Machine type with name 'c4a-standard-8-lssd' does not exist in zone 'us-central1-b'."),
          )
          expect(Clog).to receive(:emit).with("GCP service account created", anything).and_call_original
          expect(Clog).to receive(:emit).with("GCE zone retry", anything).and_call_original
          expect { nx.start }.to nap(0)
        end

        it "naps on PermissionDeniedError mentioning the service account email" do
          expect(compute_client).to receive(:insert).and_raise(
            Google::Cloud::PermissionDeniedError.new("caller lacks iam.serviceAccounts.actAs on #{sa_email}"),
          )
          expect { nx.start }.to nap(10)
        end

        it "re-raises PermissionDeniedError not mentioning the service account email" do
          expect(compute_client).to receive(:insert).and_raise(
            Google::Cloud::PermissionDeniedError.new("compute.instances.create denied"),
          )
          expect { nx.start }.to raise_error(Google::Cloud::PermissionDeniedError, /denied/)
        end
      end
    end
  end

  describe "#wait_create_op" do
    it "naps when operation is still running" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}})

      op = Google::Cloud::Compute::V1::Operation.new(status: :RUNNING)
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to nap(5)
    end

    it "hops to wait_instance_created when operation completes successfully" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}})

      op = Google::Cloud::Compute::V1::Operation.new(status: :DONE)
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to hop("wait_instance_created")
    end

    it "hops to add_user_nic without waiting for RUNNING when the VM has a management NIC" do
      add_management_nic
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}})
      expect(zone_ops_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Operation.new(status: :DONE))

      expect { nx.wait_create_op }.to hop("add_user_nic")
      expect(st.stack.first).not_to have_key("create_vm")
    end

    it "raises if the GCE operation fails" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}})

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "GENERIC_ERROR", message: "operation failed")
      op = Google::Cloud::Compute::V1::Operation.new(
        status: :DONE,
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      )
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to raise_error(RuntimeError, /GCE instance creation failed.*operation failed/)
    end

    it "skips the remaining zones of a GitHub runner VM on QUOTA_EXCEEDED" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a", "alternative_families" => ["c4a-highmem-lssd"]})
      ensure_vm_gcp_resource(vm, "a")
      create_runner_for(vm)

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "QUOTA_EXCEEDED", message: "Quota 'C4A_CPUS' exceeded.")
      op = Google::Cloud::Compute::V1::Operation.new(status: :DONE, error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]))
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to hop("start")
      expect(vm.reload.family).to eq("c4a-highmem-lssd")
      expect(st.stack.first["exclude_zones"]).to eq([])
      expect(st.stack.first["retry_zone_delay"]).to eq(5)
    end

    it "reallocates the NIC private IP and resubmits when the IP is in use by another resource" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a"})
      ensure_vm_gcp_resource(vm, "a")
      old_ip = nic.private_ipv4.network.to_s

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "IP_IN_USE_BY_ANOTHER_RESOURCE", message: "IP '#{old_ip}' is already being used by another resource.")
      op = Google::Cloud::Compute::V1::Operation.new(
        status: :DONE,
        http_error_status_code: 409,
        http_error_message: "CONFLICT",
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      )
      expect(zone_ops_client).to receive(:get).and_return(op)
      logged = nil
      expect(Clog).to receive(:emit).with("GCE VM private IP is in use by another resource, reallocating", instance_of(Hash)).and_wrap_original do |original, message, metadata|
        logged = metadata.dup
        original.call(message, metadata)
      end

      expect { nx.wait_create_op }.to hop("start")
      new_ip = nic.reload.private_ipv4
      expect(new_ip.network.to_s).not_to eq(old_ip)
      expect(new_ip.netmask.prefix_len).to eq(32)
      expect(nic.private_subnet.net4.contains(new_ip.network)).to be(true)
      expect(logged).to eq({nic_ip_reallocated: {nic: nic.ubid, from: old_ip, to: new_ip.network.to_s, error: "CONFLICT (HTTP 409); IP '#{old_ip}' is already being used by another resource. (code: IP_IN_USE_BY_ANOTHER_RESOURCE)"}})
      stack = st.stack.first
      expect(stack["create_vm"]).to be_nil
      # The zone is not at fault, so it is kept and not excluded.
      expect(stack["gcp_zone_suffix"]).to eq("a")
      expect(stack["exclude_zones"]).to be_nil
    end

    def fail_create_op_with_ip_in_use(message)
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a"})
      ensure_vm_gcp_resource(vm, "a")
      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "IP_IN_USE_BY_ANOTHER_RESOURCE", message:)
      expect(zone_ops_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Operation.new(
        status: :DONE, http_error_status_code: 409, http_error_message: "CONFLICT",
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      ))
    end

    it "reallocates only the management NIC from the management subnet when GCE names its IP" do
      mgmt_nic = add_management_nic
      old_user_ip = nic.private_ipv4.network.to_s
      old_mgmt_ip = mgmt_nic.private_ipv4.network.to_s
      fail_create_op_with_ip_in_use("IP '#{old_mgmt_ip}' is already being used by another resource.")
      logged = []
      expect(Clog).to receive(:emit).with("GCE VM private IP is in use by another resource, reallocating", instance_of(Hash)).and_wrap_original do |original, message, metadata|
        logged << metadata[:nic_ip_reallocated]
        original.call(message, metadata)
      end

      expect { nx.wait_create_op }.to hop("start")
      new_mgmt_ip = mgmt_nic.reload.private_ipv4
      expect(new_mgmt_ip.network.to_s).not_to eq(old_mgmt_ip)
      expect(new_mgmt_ip.netmask.prefix_len).to eq(32)
      expect(mgmt_nic.private_subnet.net4.contains(new_mgmt_ip.network)).to be(true)
      expect(nic.reload.private_ipv4.network.to_s).to eq(old_user_ip)
      expect(logged.map { it.slice(:nic, :from, :to) }).to eq([{nic: mgmt_nic.ubid, from: old_mgmt_ip, to: new_mgmt_ip.network.to_s}])
    end

    it "reallocates every NIC when GCE names none of their IPs" do
      mgmt_nic = add_management_nic
      old_ips = [nic, mgmt_nic].map { it.private_ipv4.network.to_s }
      fail_create_op_with_ip_in_use("IP is already being used by another resource.")
      expect(Clog).to receive(:emit).with("GCE VM private IP is in use by another resource, reallocating", instance_of(Hash)).twice.and_call_original

      expect { nx.wait_create_op }.to hop("start")
      new_ips = [nic.reload, mgmt_nic.reload].map { it.private_ipv4.network.to_s }
      expect(new_ips[0]).not_to eq(old_ips[0])
      expect(new_ips[1]).not_to eq(old_ips[1])
    end

    %w[ZONE_RESOURCE_POOL_EXHAUSTED ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS QUOTA_EXCEEDED INTERNAL_ERROR].freeze.each do |code|
      it "retries in a different zone on #{code} operation error" do
        refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a"})
        ensure_vm_gcp_resource(vm, "a")

        error_entry = Google::Cloud::Compute::V1::Errors.new(code:, message: code)
        op = Google::Cloud::Compute::V1::Operation.new(
          status: :DONE,
          error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
        )
        expect(zone_ops_client).to receive(:get).and_return(op)
        expect(Clog).to receive(:emit).with("GCE zone retry", anything).and_call_original

        expect { nx.wait_create_op }.to hop("start")
        stack = st.stack.first
        expect(stack["exclude_zones"]).to include("a")
        expect(stack["gcp_zone_suffix"]).not_to eq("a")
        expect(stack["create_vm_name"]).to be_nil
        expect(stack["retry_zone_delay"]).to eq(5)
      end
    end

    it "stashes a 5-minute backoff when all zones are exhausted on LRO error" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-c"}, "gcp_zone_suffix" => "c", "exclude_zones" => ["a", "b"]})
      ensure_vm_gcp_resource(vm, "c")

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "ZONE_RESOURCE_POOL_EXHAUSTED", message: "exhausted")
      op = Google::Cloud::Compute::V1::Operation.new(
        status: :DONE,
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      )
      expect(zone_ops_client).to receive(:get).and_return(op)
      expect(Clog).to receive(:emit).with("GCE zone retry exhausted, resetting exclusions", anything).and_call_original

      expect { nx.wait_create_op }.to hop("start")
      stack = st.stack.first
      expect(stack["exclude_zones"]).to eq([])
      expect(stack["retry_zone_delay"]).to eq(5 * 60)
    end

    it "retries from start when the LRO cannot resolve the VM service account" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a"})
      ensure_vm_gcp_resource(vm, "a")
      email = "vm-#{vm.ubid}@test-gcp-project.iam.gserviceaccount.com"

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "EXTERNAL_RESOURCE_NOT_FOUND", message: "The resource '#{email}' of type 'serviceAccount' was not found.")
      op = Google::Cloud::Compute::V1::Operation.new(
        status: :DONE,
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      )
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to hop("start")
      stack = st.stack.first
      expect(stack).not_to have_key("create_vm")
      expect(stack["retry_zone_delay"]).to eq(10)
      expect(stack["exclude_zones"]).to be_nil
    end

    it "raises on EXTERNAL_RESOURCE_NOT_FOUND that does not mention the VM service account" do
      refresh_frame(nx, new_values: {"create_vm" => {"name" => "op-123", "scope" => "zone", "scope_value" => "us-central1-a"}, "gcp_zone_suffix" => "a"})
      ensure_vm_gcp_resource(vm, "a")

      error_entry = Google::Cloud::Compute::V1::Errors.new(code: "EXTERNAL_RESOURCE_NOT_FOUND", message: "The resource 'projects/test-project/zones/us-central1-a/disks/x' was not found.")
      op = Google::Cloud::Compute::V1::Operation.new(
        status: :DONE,
        error: Google::Cloud::Compute::V1::Error.new(errors: [error_entry]),
      )
      expect(zone_ops_client).to receive(:get).and_return(op)

      expect { nx.wait_create_op }.to raise_error(RuntimeError, /GCE instance creation failed/)
    end
  end

  describe "#wait_instance_created" do
    before do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
    end

    it "updates the vm and hops to wait_sshable when instance is RUNNING" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [
          Google::Cloud::Compute::V1::NetworkInterface.new(
            access_configs: [
              Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.192.0.1"),
            ],
            ipv6_access_configs: [
              Google::Cloud::Compute::V1::AccessConfig.new(external_ipv6: "2600:1900:4000:1::1"),
            ],
          ),
        ],
      )

      expect(compute_client).to receive(:get).with(
        project: "test-gcp-project",
        zone: "us-central1-a",
        instance: "testvm",
      ).and_return(instance)
      expect(Clog).to receive(:emit).with("GCP instance created", hash_including(gcp_instance_created: "testvm@us-central1-a")).and_call_original

      expect { nx.wait_instance_created }.to hop("wait_sshable")
        .and change { vm.reload.update_firewall_rules_set? }.from(false).to(true)
      expect(vm.cores).to eq(4)
      expect(vm.allocated_at).to be_within(2).of(Time.now)
      expect(vm.assigned_vm_address.ip.to_s).to eq("35.192.0.1/32")
      expect(vm.ephemeral_net6.to_s).to eq("2600:1900:4000:1::1/128")
    end

    it "leaves the tags bound at creation alone for a VM in the GitHub runner subnet" do
      nic.private_subnet.update(name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME)
      expect(Config).to receive(:github_runner_service_project_id).and_return(project.id)
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [Google::Cloud::Compute::V1::NetworkInterface.new(network_i_p: "10.0.0.7")],
      )
      expect(compute_client).to receive(:get).and_return(instance)

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      expect(vm.reload.update_firewall_rules_set?).to be false
    end

    it "records the private IPv4 GCE assigned to a NIC created without one" do
      nic.update(private_ipv4: nil)
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [
          Google::Cloud::Compute::V1::NetworkInterface.new(
            network_i_p: "172.24.18.7",
            access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.192.0.1")],
          ),
        ],
      )
      expect(compute_client).to receive(:get).and_return(instance)

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      expect(nic.reload.private_ipv4.to_s).to eq("172.24.18.7/32")
    end

    it "keeps the private IPv4 a NIC was created with" do
      ip = nic.private_ipv4.to_s
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [Google::Cloud::Compute::V1::NetworkInterface.new(network_i_p: "172.24.18.7")],
      )
      expect(compute_client).to receive(:get).and_return(instance)

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      expect(nic.reload.private_ipv4.to_s).to eq(ip)
    end

    it "updates the sshable host" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [
          Google::Cloud::Compute::V1::NetworkInterface.new(
            access_configs: [
              Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.192.0.1"),
            ],
            ipv6_access_configs: [
              Google::Cloud::Compute::V1::AccessConfig.new(external_ipv6: "2600:1900:4000:1::1"),
            ],
          ),
        ],
      )

      expect(compute_client).to receive(:get).and_return(instance)
      expect { nx.wait_instance_created }.to hop("wait_sshable")
        .and change { vm.sshable.reload.host }.to("35.192.0.1")
    end

    context "with a management NIC" do
      before { add_management_nic }

      it "takes the customer addresses from the Dynamic NIC and the SSH host from nic0" do
        instance = Google::Cloud::Compute::V1::Instance.new(
          status: "RUNNING",
          network_interfaces: [
            Google::Cloud::Compute::V1::NetworkInterface.new(
              name: "nic0.2",
              access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.192.0.1")],
              ipv6_access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(external_ipv6: "2600:1900:4000:1::1")],
            ),
            Google::Cloud::Compute::V1::NetworkInterface.new(
              name: "nic0",
              access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.212.0.9")],
            ),
          ],
        )
        expect(compute_client).to receive(:get).and_return(instance)

        expect { nx.wait_instance_created }.to hop("wait_sshable")
        expect(vm.reload.assigned_vm_address.ip.to_s).to eq("35.192.0.1/32")
        expect(vm.ephemeral_net6.to_s).to eq("2600:1900:4000:1::1/128")
        expect(vm.sshable.reload.host).to eq("35.212.0.9")
      end

      it "takes the SSH host from the external IPv6 address of nic0 when the management NIC has no static IPv4" do
        vm.reload.management_nic.nic_gcp_resource.update(static_ip: nil)
        instance = Google::Cloud::Compute::V1::Instance.new(
          status: "RUNNING",
          network_interfaces: [
            Google::Cloud::Compute::V1::NetworkInterface.new(
              name: "nic0",
              ipv6_access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(external_ipv6: "2600:1900:4000:7::")],
            ),
            Google::Cloud::Compute::V1::NetworkInterface.new(
              name: "nic0.2",
              access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.192.0.1")],
              ipv6_access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(external_ipv6: "2600:1900:4000:1::1")],
            ),
          ],
        )
        expect(compute_client).to receive(:get).and_return(instance)

        expect { nx.wait_instance_created }.to hop("wait_sshable")
        expect(vm.reload.assigned_vm_address.ip.to_s).to eq("35.192.0.1/32")
        expect(vm.ephemeral_net6.to_s).to eq("2600:1900:4000:1::1/128")
        expect(vm.sshable.reload.host).to eq("2600:1900:4000:7::")
      end

      it "hops to add_user_nic before recording any address when the instance has no Dynamic NIC yet" do
        instance = Google::Cloud::Compute::V1::Instance.new(
          status: "RUNNING",
          network_interfaces: [
            Google::Cloud::Compute::V1::NetworkInterface.new(
              name: "nic0",
              access_configs: [Google::Cloud::Compute::V1::AccessConfig.new(nat_i_p: "35.212.0.9")],
            ),
          ],
        )
        expect(compute_client).to receive(:get).and_return(instance)

        expect { nx.wait_instance_created }.to hop("add_user_nic")
        expect(vm.reload.assigned_vm_address).to be_nil
        expect(vm.allocated_at).to be_nil
        expect(vm.sshable.reload.host).not_to eq("35.212.0.9")
        expect(vm.update_firewall_rules_set?).to be(false)
      end

      it "fails when the instance has no nic0" do
        instance = Google::Cloud::Compute::V1::Instance.new(
          status: "RUNNING",
          network_interfaces: [Google::Cloud::Compute::V1::NetworkInterface.new(name: "nic0.2")],
        )
        expect(compute_client).to receive(:get).and_return(instance)

        expect { nx.wait_instance_created }.to raise_error(RuntimeError, "GCE instance testvm has no NIC nic0")
      end
    end

    it "schedules the allocation waiting strand when the vm is allocated" do
      instance = Google::Cloud::Compute::V1::Instance.new(status: "RUNNING")
      expect(compute_client).to receive(:get).and_return(instance)
      waiting_strand = Strand.create(prog: "Test", label: "start", schedule: Time.now + 10000)
      refresh_frame(nx, new_values: {"allocated_waiting_strand_id" => waiting_strand.id})

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      expect(waiting_strand.reload.schedule).to be_within(10).of(Time.now)
    end

    it "updates the vm when instance is RUNNING without network interfaces" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [],
      )

      expect(compute_client).to receive(:get).and_return(instance)

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      vm.reload
      expect(vm.cores).to eq(4)
      expect(vm.assigned_vm_address).to be_nil
      expect(vm.ephemeral_net6).to be_nil
    end

    it "updates the vm when instance is RUNNING with empty access_configs" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "RUNNING",
        network_interfaces: [
          Google::Cloud::Compute::V1::NetworkInterface.new,
        ],
      )

      expect(compute_client).to receive(:get).and_return(instance)

      expect { nx.wait_instance_created }.to hop("wait_sshable")
      vm.reload
      expect(vm.cores).to eq(4)
      expect(vm.assigned_vm_address).to be_nil
      expect(vm.ephemeral_net6).to be_nil
    end

    it "naps if the instance is in STAGING state" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "STAGING",
        network_interfaces: [],
      )

      expect(compute_client).to receive(:get).and_return(instance)
      expect { nx.wait_instance_created }.to nap(5)
    end

    it "naps if the instance is in PROVISIONING state" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "PROVISIONING",
        network_interfaces: [],
      )

      expect(compute_client).to receive(:get).and_return(instance)
      expect { nx.wait_instance_created }.to nap(5)
    end

    it "pages and naps if the instance enters TERMINATED state" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "TERMINATED",
        network_interfaces: [],
      )

      expect(compute_client).to receive(:get).and_return(instance)
      expect(nx).to receive(:unregister_deadline).with("wait")
      expect { nx.wait_instance_created }.to nap(6 * 60 * 60)
      page = Page.from_tag_parts("GceProvisionTerminal", vm.ubid, "TERMINATED")
      expect(page.summary).to eq("GCE VM #{vm.ubid} entered terminal state TERMINATED during provisioning")
      expect(page.details["related_resources"]).to eq([vm.ubid])
      expect(page.resource_id).to eq(vm.id)
    end

    it "replaces a GitHub runner without paging when its instance enters TERMINATED state" do
      runner = create_runner_for(vm)
      instance = Google::Cloud::Compute::V1::Instance.new(status: "TERMINATED", network_interfaces: [])
      expect(compute_client).to receive(:get).and_return(instance)
      expect(Clog).to receive(:emit).with("GCE runner VM entered terminal state during provisioning", {gcp_runner_terminal: {vm: vm.ubid, status: "TERMINATED"}}).and_call_original

      expect { nx.wait_instance_created }.to hop("wait_runner_destroy")
      expect(runner.reload.destroy_set?).to be true
      expect(Page.from_tag_parts("GceProvisionTerminal", vm.ubid, "TERMINATED")).to be_nil
    end

    it "pages and naps if the instance enters SUSPENDED state" do
      instance = Google::Cloud::Compute::V1::Instance.new(
        status: "SUSPENDED",
        network_interfaces: [],
      )

      expect(compute_client).to receive(:get).and_return(instance)
      expect(nx).to receive(:unregister_deadline).with("wait")
      expect { nx.wait_instance_created }.to nap(6 * 60 * 60)
      page = Page.from_tag_parts("GceProvisionTerminal", vm.ubid, "SUSPENDED")
      expect(page.summary).to eq("GCE VM #{vm.ubid} entered terminal state SUSPENDED during provisioning")
      expect(page.details["related_resources"]).to eq([vm.ubid])
      expect(page.resource_id).to eq(vm.id)
    end
  end

  describe "#add_user_nic" do
    before do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
      ensure_nic_gcp_resource(nic, static_ip: "35.192.0.1")
      add_management_nic
    end

    it "adds the user NIC as a VLAN Dynamic NIC on nic0 and hops to wait_add_user_nic_op" do
      expect(compute_client).to receive(:add_network_interface) do |args|
        expect(args.slice(:project, :zone, :instance)).to eq(project: "test-gcp-project", zone: "us-central1-a", instance: "testvm")
        ni = args[:network_interface_resource]
        expect(ni.network).to eq("projects/test-gcp-project/global/networks/ubicloud-#{project.ubid}-#{location.ubid}")
        expect(ni.subnetwork).to eq("projects/test-gcp-project/regions/us-central1/subnetworks/ubicloud-#{nic.private_subnet.ubid}")
        expect(ni.network_i_p).to eq(nic.private_ipv4.network.to_s)
        expect(ni.parent_nic_name).to eq("nic0")
        expect(ni.vlan).to eq(2)
        expect(ni.stack_type).to eq("IPV4_IPV6")
        expect(ni.access_configs.map { [it.nat_i_p, it.network_tier] }).to eq([["35.192.0.1", "PREMIUM"]])
        expect(ni.ipv6_access_configs.map(&:type)).to eq(["DIRECT_IPV6"])
        instance_double(Gapic::GenericLRO::Operation, name: "op-add-nic")
      end

      expect { nx.add_user_nic }.to hop("wait_add_user_nic_op")
      expect(st.stack.first["add_user_nic"]).to eq("name" => "op-add-nic", "scope" => "zone", "scope_value" => "us-central1-a")
    end

    it "hops to wait_instance_created when the Dynamic NIC already exists" do
      expect(compute_client).to receive(:add_network_interface).and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect { nx.add_user_nic }.to hop("wait_instance_created")
    end
  end

  describe "#wait_add_user_nic_op" do
    before do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a", "add_user_nic" => {"name" => "op-add-nic", "scope" => "zone", "scope_value" => "us-central1-a"}})
    end

    def add_nic_op(**)
      expect(zone_ops_client).to receive(:get).with(project: "test-gcp-project", zone: "us-central1-a", operation: "op-add-nic")
        .and_return(Google::Cloud::Compute::V1::Operation.new(**))
    end

    def add_nic_error(code, message)
      Google::Cloud::Compute::V1::Error.new(errors: [Google::Cloud::Compute::V1::Errors.new(code:, message:)])
    end

    it "naps while the operation is running" do
      add_nic_op(status: :RUNNING)
      expect { nx.wait_add_user_nic_op }.to nap(5)
    end

    it "clears the operation and hops to wait_instance_created when it is done" do
      add_nic_op(status: :DONE)
      expect { nx.wait_add_user_nic_op }.to hop("wait_instance_created")
      expect(st.stack.first).not_to have_key("add_user_nic")
    end

    it "reallocates only the user NIC IP and retries when GCE reports it in use" do
      mgmt_nic = add_management_nic
      old_user_ip = nic.private_ipv4.network.to_s
      old_mgmt_ip = mgmt_nic.private_ipv4.network.to_s
      add_nic_op(status: :DONE, error: add_nic_error("IP_IN_USE_BY_ANOTHER_RESOURCE", "IP '#{old_mgmt_ip}' is already being used by another resource."))
      expect(Clog).to receive(:emit).with("GCE VM private IP is in use by another resource, reallocating", hash_including(:nic_ip_reallocated)).and_call_original

      expect { nx.wait_add_user_nic_op }.to hop("add_user_nic")
      expect(nic.reload.private_ipv4.network.to_s).not_to eq(old_user_ip)
      expect(mgmt_nic.reload.private_ipv4.network.to_s).to eq(old_mgmt_ip)
      expect(st.stack.first).not_to have_key("add_user_nic")
    end

    it "raises on any other operation error" do
      add_nic_op(status: :DONE, error: add_nic_error("QUOTA_EXCEEDED", "Quota exceeded"))
      expect { nx.wait_add_user_nic_op }.to raise_error(RuntimeError, "GCE user NIC attachment failed: Quota exceeded (code: QUOTA_EXCEEDED)")
    end
  end

  describe "#wait_sshable" do
    it "decrements the semaphore and pushes update_firewall_rules when it is set" do
      nx.incr_update_firewall_rules
      expect { nx.wait_sshable }.to hop("update_firewall_rules", "Vnet::Gcp::UpdateFirewallRules")
        .and change { vm.update_firewall_rules_set?(cached: false) }.from(true).to(false)
    end

    it "pushes update_firewall_rules again for a semaphore set while the rules were added" do
      st.update(retval: Sequel.pg_jsonb({"msg" => "firewall rule is added"}))
      nx.incr_update_firewall_rules
      expect { nx.wait_sshable }.to hop("update_firewall_rules", "Vnet::Gcp::UpdateFirewallRules")
    end

    context "with a public ipv4" do
      before { AssignedVmAddress.create(dst_vm_id: vm.id, ip: "10.0.0.1/32") }

      it "naps if the port is not open yet" do
        expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5).and_raise Errno::ECONNREFUSED
        expect { nx.wait_sshable }.to nap(1)
        expect(nx.ssh_port_open).to be_nil
      end

      it "hops to create_billing_record if sshable" do
        expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5)
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5)
        expect { nx.wait_sshable }.to hop("create_billing_record")
      end

      it "naps and remembers the open port if the ssh key is not installed yet" do
        expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5)
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5).and_raise Net::SSH::AuthenticationFailed.new("runneradmin")
        expect { nx.wait_sshable }.to nap(1)
        expect(nx.ssh_port_open).to be true
      end

      it "does not check the port again once it answered" do
        refresh_frame(nx, new_values: {"ssh_port_open" => true})
        expect(Socket).not_to receive(:tcp)
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5)
        expect { nx.wait_sshable }.to hop("create_billing_record")
      end

      it "naps if the ssh command times out" do
        expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5)
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5).and_raise Sshable::SshTimeout.new("true", "", "", nil, nil)
        expect { nx.wait_sshable }.to nap(1)
        expect(nx.ssh_port_open).to be true
      end

      it "naps if sshd drops the connection" do
        refresh_frame(nx, new_values: {"ssh_port_open" => true})
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5).and_raise Net::SSH::Disconnect
        expect { nx.wait_sshable }.to nap(1)
      end
    end

    it "hops to create_billing_record if ipv4 is not available" do
      expect(vm.ip4).to be_nil
      expect { nx.wait_sshable }.to hop("create_billing_record")
    end

    context "with a management NIC" do
      let(:route_command) { "ip -o route show default; ip -o -6 route show default" }
      let(:mgmt_nic) { add_management_nic }

      let(:netplan_command) {
        netplan = GcpDualNicNetplan.new(
          mgmt_ip: mgmt_nic.private_ipv4.network.to_s, mgmt_gateway: "100.64.0.1",
          user_ip: nic.private_ipv4.network.to_s, user_gateway: nic.private_subnet.net4.nth(1).to_s, mgmt_ipv6: false,
        )
        NetSsh.command("sudo systemd-run --quiet --collect bash -c :script", script: netplan.script)
      }

      before do
        mgmt_nic
        vm.sshable.update(host: "35.212.0.9")
        expect(Socket).to receive(:tcp).with("35.212.0.9", 22, connect_timeout: 0.5)
        expect(nx.vm.sshable).to receive(:_cmd).with("true", timeout: 5)
      end

      it "hops to create_billing_record once both default routes use the user NIC" do
        expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_return(
          "default via 10.0.0.1 dev user-nic proto static \ndefault via fe80::1 dev user-nic proto static metric 1024 pref medium\n",
        )
        expect { nx.wait_sshable }.to hop("create_billing_record")
      end

      it "starts the detached netplan script once and naps while a default route still uses nic0" do
        expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_return(
          "default via 100.64.0.1 dev enp0s2 proto dhcp src 100.64.0.5 metric 100 \n",
        )
        expect(nx.vm.sshable).to receive(:_cmd).with(netplan_command).once.and_return("")
        expect { nx.wait_sshable }.to nap(5)
        expect(st.stack.first["user_nic_netplan_started"]).to be(true)
      end

      it "retries starting the netplan script when SSH drops while starting it" do
        expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_return("default via 100.64.0.1 dev enp0s2 \n")
        expect(nx.vm.sshable).to receive(:_cmd).with(netplan_command).and_raise(Errno::ECONNRESET)
        expect { nx.wait_sshable }.to nap(5)
        expect(st.stack.first).not_to have_key("user_nic_netplan_started")
      end

      it "raises when starting the netplan script fails" do
        expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_return("default via 100.64.0.1 dev enp0s2 \n")
        expect(nx.vm.sshable).to receive(:_cmd).with(netplan_command).and_raise(Sshable::SshError.new("systemd-run", "", "sudo: not found", 1, nil))
        expect { nx.wait_sshable }.to raise_error(Sshable::SshError, /command exited with an error/)
      end

      context "when the netplan script has been started" do
        before { refresh_frame(nx, new_values: {"user_nic_netplan_started" => true}) }

        it "naps without restarting it while the IPv6 default route is missing" do
          expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_return(
            "default via 10.0.0.1 dev user-nic proto static \n",
          )
          expect { nx.wait_sshable }.to nap(5)
        end

        it "naps while SSH does not work" do
          expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_raise(Errno::ECONNREFUSED)
          expect { nx.wait_sshable }.to nap(5)
        end

        it "naps while the route command times out" do
          expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_raise(Sshable::SshTimeout.new(route_command, "", "", nil, nil))
          expect { nx.wait_sshable }.to nap(5)
        end
      end

      it "raises when the route command fails" do
        expect(nx.vm.sshable).to receive(:_cmd).with(route_command, timeout: 5).and_raise(Sshable::SshError.new(route_command, "", "ip: not found", 127, nil))
        expect { nx.wait_sshable }.to raise_error(Sshable::SshError, /command exited with an error/)
      end
    end
  end

  describe "#create_billing_record" do
    before do
      nx.vm.update(allocated_at: Time.now - 100)
      expect(Clog).to receive(:emit).with("vm provisioned", instance_of(Array)).and_call_original
    end

    it "does not create billing records when the project is not billable" do
      vm.project.update(billable: false)
      expect { nx.create_billing_record }.to hop("wait")
      expect(BillingRecord.all).to be_empty
    end

    it "creates billing records for vm" do
      expect { nx.create_billing_record }.to hop("wait")
        .and change(BillingRecord, :count).from(0).to(1)
        .and change { vm.reload.display_state }.from("creating").to("running")
      expect(vm.active_billing_records.first.billing_rate["resource_type"]).to eq("VmVCpu")
      expect(vm.provisioned_at).to be_within(2).of(Time.now)
    end

    it "schedules the waiting strand if the frame has one" do
      waiting_strand = Strand.create(prog: "Test", label: "start", schedule: Time.now + 10000)
      refresh_frame(nx, new_values: {"waiting_strand_id" => waiting_strand.id})

      expect { nx.create_billing_record }.to hop("wait")
      expect(waiting_strand.reload.schedule).to be_within(10).of(Time.now)
    end
  end

  describe "#wait" do
    it "naps when nothing to do" do
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "hops to update_firewall_rules when needed" do
      nx.incr_update_firewall_rules
      expect { nx.wait }.to hop("update_firewall_rules")
    end
  end

  describe "#update_firewall_rules" do
    it "pushes firewall rules prog, returning to wait" do
      nx.incr_update_firewall_rules
      expect { nx.update_firewall_rules }.to hop(:update_firewall_rules, "Vnet::Gcp::UpdateFirewallRules") { it.strand_update_args[:stack].first["link"] == [st.prog, "wait"] }
      expect(Semaphore.where(strand_id: st.id, name: "update_firewall_rules").all).to be_empty
    end
  end

  describe "#wait_runner_destroy" do
    it "naps until the runner destroys the VM" do
      expect { nx.wait_runner_destroy }.to nap(60 * 60)
    end
  end

  describe "#prevent_destroy" do
    it "registers a deadline and naps while preventing" do
      expect { nx.prevent_destroy }.to nap(30)
      expect(nx.strand.stack.first["deadline_target"]).to eq("destroy")
      expect(Time.new(nx.strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 24 * 60 * 60)
    end
  end

  describe "#destroy" do
    before do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "a"})
    end

    it "prevents destroy if the semaphore set" do
      nx.incr_prevent_destroy
      expect(Clog).to receive(:emit).with("Destroy prevented by the semaphore").and_call_original
      expect { nx.destroy }.to hop("prevent_destroy")
    end

    it "deletes the GCE instance and hops to wait_destroy_op" do
      op = instance_double(Gapic::GenericLRO::Operation, name: "op-del-123")
      expect(compute_client).to receive(:delete).with(
        project: "test-gcp-project",
        zone: "us-central1-a",
        instance: "testvm",
      ).and_return(op)

      expect { nx.destroy }.to hop("wait_destroy_op")
      expect(st.stack.first.dig("delete_vm", "name")).to eq("op-del-123")
    end

    it "handles already-deleted instances by hopping to finalize_destroy" do
      expect(compute_client).to receive(:delete).and_raise(Google::Cloud::NotFoundError.new("not found"))
      expect { nx.destroy }.to hop("finalize_destroy")
    end

    it "uses zone from VM strand frame when NIC is already destroyed" do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c"})
      nx.vm.nics.each do |n|
        n.strand.destroy
        n.destroy
      end

      op = instance_double(Gapic::GenericLRO::Operation, name: "op-del-zone")
      expect(compute_client).to receive(:delete).with(
        project: "test-gcp-project",
        zone: "us-central1-c",
        instance: "testvm",
      ).and_return(op)

      expect { nx.destroy }.to hop("wait_destroy_op")
    end
  end

  describe "#wait_destroy_op" do
    before do
      refresh_frame(nx, new_values: {"delete_vm" => {"name" => "op-del-123", "scope" => "zone", "scope_value" => "us-central1-a"}})
    end

    it "naps when operation is still running" do
      op = Google::Cloud::Compute::V1::Operation.new(status: :RUNNING)
      expect(zone_ops_client).to receive(:get).and_return(op)
      expect { nx.wait_destroy_op }.to nap(5)
    end

    it "hops to finalize_destroy when operation completes" do
      op = Google::Cloud::Compute::V1::Operation.new(status: :DONE)
      expect(zone_ops_client).to receive(:get).and_return(op)
      expect { nx.wait_destroy_op }.to hop("finalize_destroy")
    end

    it "raises when operation completes with an error" do
      error = Google::Cloud::Compute::V1::Error.new(errors: [Google::Cloud::Compute::V1::Errors.new(code: "RESOURCE_NOT_FOUND", message: "instance not found")])
      op = Google::Cloud::Compute::V1::Operation.new(status: :DONE, error:)
      expect(zone_ops_client).to receive(:get).and_return(op)
      expect { nx.wait_destroy_op }.to raise_error(RuntimeError, /GCE instance deletion failed/)
    end
  end

  describe "#finalize_destroy" do
    it "destroys the vm and pops" do
      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
    end

    it "detaches NIC and increments destroy when NIC exists" do
      expect(nic.vm_id).to eq(vm.id)

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      expect(nic.reload.vm_id).to be_nil
      expect(Semaphore.where(strand_id: nic.strand.id, name: "destroy").count).to eq(1)
    end

    it "detaches and destroys every NIC, including a management NIC" do
      mgmt_subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "mgmt-subnet", location_id: location.id).subject
      mgmt_nic = Prog::Vnet::NicNexus.assemble(mgmt_subnet.id, name: "testvm-mgmt-nic", is_management: true).subject
      mgmt_nic.update(vm_id: vm.id)

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      [nic, mgmt_nic].each do |n|
        expect(n.reload.vm_id).to be_nil
        expect(Semaphore.where(strand_id: n.id, name: "destroy").count).to eq(1)
      end
    end

    it "destroys a VM whose NICs are already gone" do
      vm.nics.each { |n|
        n.strand.destroy
        n.destroy
      }

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      expect(Vm[vm.id]).to be_nil
    end

    it "skips service account deletion for a GitHub runner VM" do
      ensure_vm_gcp_resource(vm, "a")
      create_runner_for(vm)
      expect(Config).to receive(:gcp_postgres_iam_access).and_return(true)
      expect(nx.send(:credential)).not_to receive(:iam_client)

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
    end

    it "skips service account deletion when the VM never had one" do
      ensure_vm_gcp_resource(vm, "a")
      expect(VmGcpResource[vm.id].service_account_email).to be_nil
      expect(nx.send(:credential)).not_to receive(:iam_client)

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
    end

    context "when the VM has a service account" do
      let(:iam_client) { instance_double(Google::Apis::IamV1::IamService) }
      let(:sa_email) { "vm-#{vm.ubid}@test-gcp-project.iam.gserviceaccount.com" }

      before do
        ensure_vm_gcp_resource(vm, "a")
        VmGcpResource[vm.id].update(service_account_email: sa_email)
        allow(nx.send(:credential)).to receive(:iam_client).and_return(iam_client)
      end

      it "deletes the service account" do
        expect(iam_client).to receive(:delete_project_service_account)
          .with("projects/-/serviceAccounts/#{sa_email}")

        expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      end

      it "deletes the derived account even when the email was never recorded" do
        VmGcpResource[vm.id].update(service_account_email: nil)
        expect(Config).to receive(:gcp_postgres_iam_access).and_return(true)
        expect(iam_client).to receive(:delete_project_service_account)
          .with("projects/-/serviceAccounts/#{sa_email}")

        expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      end

      it "ignores an already-deleted service account" do
        expect(iam_client).to receive(:delete_project_service_account).and_raise(
          Google::Apis::ClientError.new("Not Found", status_code: 404),
        )

        expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      end

      it "ignores the 403 IAM returns for a missing account under the project wildcard" do
        expect(iam_client).to receive(:delete_project_service_account).and_raise(
          Google::Apis::ClientError.new("Forbidden", status_code: 403),
        )

        expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      end

      it "re-raises other errors from service account deletion" do
        expect(iam_client).to receive(:delete_project_service_account).and_raise(
          Google::Apis::ClientError.new("Internal", status_code: 500),
        )

        expect { nx.finalize_destroy }.to raise_error(Google::Apis::ClientError, /Internal/)
        expect(vm).to exist
      end
    end

    it "does not raise a foreign key violation on destroy because run_command.vm_id cascades" do
      RunCommand.create(vm_id: vm.id, command: "fetch_serial_log")

      expect { nx.finalize_destroy }.to exit({"msg" => "vm destroyed"})
      expect(RunCommand.where(vm_id: vm.id).empty?).to be(true)
    end
  end

  describe "helper methods" do
    it "picks an -lssd machine type when the VM has non-boot volumes" do
      nx.vm.update(family: "c4a-standard-lssd", vcpus: 8)
      VmStorageVolume.create(vm_id: vm.id, size_gib: 375, boot: false, use_bdev_ubi: false, disk_index: 1)
      expect(nx.send(:gce_machine_type)).to eq("c4a-standard-8-lssd")
    end

    it "picks a plain machine type when the VM only has a boot volume" do
      nx.vm.update(family: "c4a-standard-lssd", vcpus: 8)
      expect(nx.send(:gce_machine_type)).to eq("c4a-standard-8")
    end

    it "never suffixes a family without an -lssd machine type" do
      nx.vm.update(family: "n2d-standard", vcpus: 16)
      VmStorageVolume.create(vm_id: vm.id, size_gib: 9000, boot: false, use_bdev_ubi: false, disk_index: 1)
      expect(nx.send(:gce_machine_type)).to eq("n2d-standard-16")
    end

    it "reads GCP zone suffix from VM strand frame" do
      refresh_frame(nx, new_values: {"gcp_zone_suffix" => "c"})
      expect(nx.send(:gcp_zone)).to eq("us-central1-c")
    end

    it "samples from available AZ suffixes when not set in strand" do
      new_frame = nx.strand.stack.first.dup
      refresh_frame(nx, new_frame:)
      zone = nx.send(:gcp_zone)
      expect(zone).to match(/\Aus-central1-[abc]\z/)
    end

    it "returns the GCP region from location name" do
      expect(nx.send(:gcp_region)).to eq("us-central1")
    end

    describe "#gce_source_image" do
      it "returns projects/ paths as-is" do
        nx.vm.update(boot_image: "projects/my-project/global/images/my-image")
        expect(nx.send(:gce_source_image)).to eq("projects/my-project/global/images/my-image")
      end

      it "maps ubuntu-noble to the correct GCE family for x64" do
        nx.vm.update(boot_image: "ubuntu-noble", arch: "x64")
        expect(nx.send(:gce_source_image)).to eq("projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64")
      end

      it "maps ubuntu-noble to the correct GCE family for arm64" do
        nx.vm.update(boot_image: "ubuntu-noble", arch: "arm64")
        expect(nx.send(:gce_source_image)).to eq("projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-arm64")
      end

      it "maps ubuntu-jammy to the correct GCE family for x64" do
        nx.vm.update(boot_image: "ubuntu-jammy", arch: "x64")
        expect(nx.send(:gce_source_image)).to eq("projects/ubuntu-os-cloud/global/images/family/ubuntu-2204-lts-amd64")
      end

      it "raises for unknown boot images" do
        nx.vm.update(boot_image: "unknown-image")
        expect { nx.send(:gce_source_image) }.to raise_error(RuntimeError, /Unknown boot image/)
      end
    end

    describe "#location_az_for" do
      it "returns the location_az for a known suffix" do
        expect(nx.send(:location_az_for, "a")).to eq(LocationAz[location_id: location.id, az: "a"])
      end

      it "raises when no location_az row exists for the suffix" do
        expect { nx.send(:location_az_for, "z") }.to raise_error(RuntimeError, %r{no location_az row for gcp-us-central1/z})
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../../model/spec_helper"
require "netaddr"
require "octokit"
require "open3"

RSpec.describe Prog::Github::GithubRunnerNexus do
  subject(:nx) {
    described_class.new(runner.strand).tap { it.instance_variable_set(:@github_runner, runner) }
  }

  let(:runner) do
    customer_project = Project.create(name: "customer")
    runner_project = Project.create(name: "runner-service")
    installation_id = GithubInstallation.create(installation_id: 123, project_id: customer_project.id, name: "ubicloud", type: "Organization", created_at: now - 8 * 24 * 60 * 60).id
    vm_id = create_vm(location_id: Location::GITHUB_RUNNERS_ID, project_id: runner_project.id, boot_image: "github-ubuntu-2204").id
    Sshable.create_with_id(vm_id)
    runner = GithubRunner.create(installation_id:, vm_id:, location_id: Location::GITHUB_RUNNERS_ID, repository_name: "test-repo", label: "ubicloud-standard-4", actual_label: "ubicloud-standard-4", created_at: now, allocated_at: now + 10, ready_at: now + 20, runner_id: 123, job_id: 123, job_started_at: Time.utc(2026, 2, 5, 18))
    Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "start")
    runner
  end
  let(:vm) { runner.vm }
  let(:installation) { runner.installation }
  let(:project) { installation.project }
  let(:client) { instance_double(Octokit::Client) }
  let(:now) { Time.utc(2026, 2, 5, 19, 0) }
  let(:gcp_location) { Location.create(name: "gcp-europe-west3", provider: "gcp", project_id: vm.project_id, display_name: "gcp-europe-west3", ui_name: "GCP Frankfurt", visible: false) }
  let(:boot_bug_grep) { "sudo grep -qszE EXT4-fs\\ error.\\*ext4_mb_generate_buddy.\\*block\\ bitmap\\ and\\ bg\\ descriptor\\ inconsistent\\|kernel\\ BUG\\ at\\ arch/x86/kernel/alternative.c:\\[0-9\\]+\\|GRUB_FORCE_PARTUUID\\ set,\\ attempting\\ initrdless\\ boot\\\\.\\\\s\\*\\$\\|EFI\\ stub:\\ WARNING:\\ Decompression\\ failed:\\ ZSTD-compressed\\ data\\ is\\ corrupt\\|EFI\\ stub:\\ ERROR:\\ Failed\\ to\\ decompress\\ kernel\\|Failed\\ to\\ start\\ cloud-init-main\\\\.service /vm/#{vm.inhost_name}/serial.log && echo match || true" }

  let(:gcp_runner_subnet) {
    PrivateSubnet.create(name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME, location_id: gcp_location.id, net4: "10.20.0.0/16", net6: "fd30:1:2:3::/64", state: "waiting", project_id: vm.project_id)
  }

  def enable_gcp_spill
    project.set_ff_gcp_alien_runners_ratio(0.05)
    allow(Config).to receive_messages(
      github_runner_gcp_location_id: gcp_location.id,
      github_runner_gcp_private_subnet_id: gcp_runner_subnet.id,
    )
  end

  before do
    allow(Config).to receive(:github_runner_service_project_id).and_return(vm.project_id)
    allow(Github).to receive(:installation_client).and_return(client)
    allow(Time).to receive(:now).and_return(now)
  end

  def runner_duration(stage, concurrency_limited: "false")
    control_plane_metric(:github_runner_duration_seconds, stage:, vm_size: "standard-4", arch: "x64", concurrency_limited:)
  end

  def add_aws_vpc(installation)
    location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
    expect(Config).to receive(:github_runner_aws_location_id).at_least(:once).and_return(location.id)
    ps = PrivateSubnet.create(name: "installation-subnet-#{installation.installation_id}", location_id: location.id, net4: "10.0.0.0/17", net6: "fd10::/64", project_id: vm.project_id)
    installation.add_private_subnet(ps)
  end

  def create_aws_vm(**)
    location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
    expect(Config).to receive(:github_runner_aws_location_id).at_least(:once).and_return(location.id)
    create_vm(name: "aws-vm", location_id: location.id, project_id: vm.project_id, **)
  end

  describe ".assemble" do
    it "creates github runner and vm with sshable" do
      runner = described_class.assemble(installation, repository_name: "test-repo", label: "ubicloud").subject

      expect(runner).not_to be_nil
      expect(runner.repository_name).to eq("test-repo")
      expect(runner.label).to eq("ubicloud")
    end

    it "creates github runner with custom size" do
      runner = described_class.assemble(installation, repository_name: "test-repo", label: "ubicloud-standard-8").subject

      expect(runner).not_to be_nil
      expect(runner.repository_name).to eq("test-repo")
      expect(runner.label).to eq("ubicloud-standard-8")
    end

    it "schedules the runner strand at the given time" do
      runner = described_class.assemble(installation, repository_name: "test-repo", label: "ubicloud", schedule: now + 30).subject

      expect(runner.strand.schedule).to eq(now + 30)
    end

    it "fails if label is not valid" do
      expect {
        described_class.assemble(installation, repository_name: "test-repo", label: "ubicloud-standard-1")
      }.to raise_error RuntimeError, "Invalid GitHub runner label: ubicloud-standard-1"
    end
  end

  describe ".pick_vm" do
    it "provisions a VM if the pool is not existing" do
      vm = nx.pick_vm
      expect(vm.pool_id).to be_nil
      expect(vm.sshable.unix_user).to eq("runneradmin")
      expect(vm.unix_user).to eq("runneradmin")
      expect(vm.family).to eq("standard")
      expect(vm.vcpus).to eq(4)
      expect(vm.project_id).to eq(Config.github_runner_service_project_id)
    end

    it "uses ch_version 53.0 if randomly selected" do
      expect(Config).to receive(:github_actions_ch_53_percent).and_return(100)
      vm = nx.pick_vm
      expect(vm.strand.stack[0]["ch_version"]).to eq "53.0"
    end

    it "does not specify ch_version if not randomly selected" do
      expect(Config).to receive(:github_actions_ch_53_percent).and_return(0)
      vm = nx.pick_vm
      expect(vm.strand.stack[0]["ch_version"]).to be_nil
    end

    it "does not specify ch_version for alien vms even if randomly selected" do
      expect(Config).not_to receive(:github_actions_ch_53_percent)
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.location.aws?).to be(true)
      expect(picked_vm.strand.stack[0]["ch_version"]).to be_nil
    end

    it "provisions a vm with runner metrics when the project enables runner metrics" do
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      create_vm(pool_id: pool.id, display_state: "running")
      project.set_ff_github_runner_metrics(true)
      picked_vm = nx.pick_vm
      expect(picked_vm.pool_id).to be_nil
      expect(picked_vm.strand.stack[0]["runner_metrics"]).to be(true)
    end

    it "provisions alien vms without runner metrics" do
      project.set_ff_github_runner_metrics(true)
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.strand.stack[0]["runner_metrics"]).to be(false)
    end

    it "provisions a new vm if pool is valid but there is no vm" do
      VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2204", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = nx.pick_vm
      expect(vm.pool_id).to be_nil
      expect(vm.sshable.unix_user).to eq("runneradmin")
      expect(vm.family).to eq("standard")
      expect(vm.vcpus).to eq(4)
    end

    it "uses the existing vm if pool can pick one" do
      installation.update(allocator_preferences: {})
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running")
      picked_vm = nx.pick_vm
      expect(vm.id).to eq(picked_vm.id)
    end

    it "uses the premium vm pool if the installation prefers premium runners" do
      pool = VmPool.create(size: 2, vm_size: "premium-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running", family: "premium")
      expect(installation).to receive(:premium_runner_enabled?).and_return(true)
      picked_vm = nx.pick_vm
      expect(vm.id).to eq(picked_vm.id)
      expect(picked_vm.family).to eq("premium")
    end

    it "uses the premium vm pool if a free premium upgrade is enabled" do
      pool = VmPool.create(size: 2, vm_size: "premium-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running", family: "premium")
      expect(installation).to receive(:premium_runner_enabled?).and_return(false)
      expect(installation).to receive(:free_runner_upgrade?).and_return(true)
      picked_vm = nx.pick_vm
      expect(vm.id).to eq(picked_vm.id)
      expect(picked_vm.family).to eq("premium")
    end

    it "skips pool if feature flag is enabled even when the pool has a vm" do
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running")
      project.set_ff_skip_runner_pool(true)
      expect(Prog::Vm::Nexus).to receive(:assemble_with_sshable).and_call_original
      picked_vm = nx.pick_vm
      expect(vm.id).not_to eq(picked_vm.id)
      expect(picked_vm.pool_id).to be_nil
      expect(picked_vm.vm_storage_volumes.first.track_written).to be(false)
      expect(picked_vm.strand.stack.first["waiting_strand_id"]).to eq(runner.id)
      expect(picked_vm.strand.stack.first["allocated_waiting_strand_id"]).to eq(runner.id)
    end

    it "skips pool if the location preferences of the installation exclude github-runners even when the pool has a vm" do
      installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"], "location_filter" => [Location::LEASEWEB_WDC02_ID], "location_preference" => [Location::LEASEWEB_WDC02_ID]})
      pool = VmPool.create(size: 2, vm_size: "premium-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running", family: "premium")
      expect(Prog::Vm::Nexus).to receive(:assemble_with_sshable).and_call_original
      picked_vm = nx.pick_vm
      expect(vm.id).not_to eq(picked_vm.id)
      expect(picked_vm.pool_id).to be_nil
    end

    it "uses the pool if the location preferences of the installation include github-runners" do
      installation.update(allocator_preferences: {"location_filter" => [Location::GITHUB_RUNNERS_ID, Location::HETZNER_FSN1_ID]})
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running")
      expect(nx.pick_vm.id).to eq(vm.id)
    end

    it "skips pool if the installation has server model preferences even when the pool has a vm" do
      installation.update(allocator_preferences: {"server_model_preference" => ["AX162-R"]})
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running")
      expect(Prog::Vm::Nexus).to receive(:assemble_with_sshable).and_call_original
      picked_vm = nx.pick_vm
      expect(vm.id).not_to eq(picked_vm.id)
      expect(picked_vm.pool_id).to be_nil
    end

    it "uses alien vms by given ratio" do
      project.set_ff_aws_alien_runners_ratio(0.5)
      expect(nx).to receive(:rand).and_return(0.4)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m8a")
      expect(picked_vm.location.aws?).to be(true)
      expect(picked_vm.boot_image).to eq(Config.github_ubuntu_2404_x64_aws_ami_version)
      expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m7a"])
      expect(picked_vm.user_nic.strand.stack.first["use_eip"]).to be(false)
    end

    it "does not use alien vms for large vcpu runners" do
      runner.update(label: "ubicloud-standard-60")
      project.set_ff_aws_alien_runners_ratio(1.0)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("standard")
      expect(picked_vm.location.aws?).to be(false)
    end

    describe "for a spilled over x64 runner" do
      before do
        runner.incr_spill_over
        location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
        LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
        LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
        expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      end

      it "uses an Intel alien vm for a standard label" do
        installation.update(allocator_preferences: {})
        picked_vm = nx.pick_vm
        expect(picked_vm.family).to eq("m8i")
        expect(picked_vm.location.aws?).to be(true)
        expect(picked_vm.boot_image).to eq(Config.github_ubuntu_2404_x64_aws_ami_version)
        expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m7i"])
        expect(picked_vm.strand.stack.first["nested_virtualization"]).to be(false)
      end

      it "uses an AMD alien vm for a premium label" do
        installation.update(allocator_preferences: {})
        runner.update(label: "ubicloud-premium-4")
        picked_vm = nx.pick_vm
        expect(picked_vm.family).to eq("m8a")
        expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m7a"])
      end

      it "uses an AMD alien vm for a standard label if the installation prefers premium runners" do
        installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"]})
        picked_vm = nx.pick_vm
        expect(picked_vm.family).to eq("m8a")
        expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m7a"])
      end
    end

    it "uses a 32 vCPU alien vm for 30 vCPU runners if spilled over" do
      runner.update(label: "ubicloud-standard-30")
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m8a")
      expect(picked_vm.vcpus).to eq(32)
      expect(picked_vm.location.aws?).to be(true)
    end

    it "uses an Intel alien vm with nested virtualization for KVM repositories if spilled over, ignoring the case of their names" do
      runner.update(label: "ubicloud-standard-30")
      runner.incr_spill_over
      project.set_ff_kvm_alien_runner_repositories([runner.repository_name.upcase])
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m8i")
      expect(picked_vm.vcpus).to eq(32)
      expect(picked_vm.location.aws?).to be(true)
      expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m7i"])
      expect(picked_vm.strand.stack.first["nested_virtualization"]).to be(true)
    end

    it "uses an AMD alien vm without nested virtualization if KVM is enabled only for other repositories" do
      runner.incr_spill_over
      project.set_ff_kvm_alien_runner_repositories(["other-repo"])
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m8a")
      expect(picked_vm.strand.stack.first["nested_virtualization"]).to be(false)
    end

    it "uses alien arm64 vms if spilled over" do
      runner.update(label: "ubicloud-arm")
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m7g")
      expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["m8g", "m9g"])
      expect(picked_vm.location.aws?).to be(true)
      expect(picked_vm.boot_image).to eq(Config.github_ubuntu_2404_arm64_aws_ami_version)
    end

    describe "for a spilled over premium runner whose GCP draw misses" do
      before do
        runner.update(label: "ubicloud-premium-8")
        runner.incr_spill_over
        enable_gcp_spill
        location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
        LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
        LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
        expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      end

      it "places it on AWS" do
        expect(nx).to receive(:rand).and_return(0.05)
        expect(nx.pick_vm.location.aws?).to be(true)
      end
    end

    describe "for a spilled over runner drawn for gcp" do
      before do
        runner.update(label: "ubicloud-premium-8")
        runner.incr_spill_over
        enable_gcp_spill
        project.set_ff_gcp_alien_runners_ratio(1.0)
        LocationCredentialGcp.create_with_id(gcp_location, project_id: "runner-gcp", service_account_email: "runner@runner-gcp.iam.gserviceaccount.com", credentials_json: "{}")
      end

      it "places it on n4d in the shared GCP runner subnet" do
        expect(Clog).to receive(:emit).with("spilled runner to gcp", {gcp_spilled_runner: {label: "ubicloud-premium-8", repository_name: "test-repo"}}).and_call_original
        picked_vm = nx.pick_vm
        expect(picked_vm.location_id).to eq(gcp_location.id)
        expect(picked_vm.family).to eq("n4d-standard")
        expect(picked_vm.vcpus).to eq(8)
        expect(picked_vm.boot_image).to eq(Config.github_ubuntu_2404_x64_gce_image)
        expect(picked_vm.strand.stack.first["alternative_families"]).to eq(["c4-standard-lssd"])
        expect(picked_vm.nics.map(&:private_subnet_id)).to eq([gcp_runner_subnet.id])
        expect(picked_vm.user_nic.private_ipv4).to be_nil
        expect(picked_vm.user_nic.strand.stack.first["use_eip"]).to be(false)
        expect(installation.private_subnets).to be_empty
      end

      it "places a 30 vCPU runner on a 32 vCPU n4d with the image of its Ubuntu version" do
        runner.update(label: "ubicloud-premium-30-ubuntu-2204")
        picked_vm = nx.pick_vm
        expect(picked_vm.family).to eq("n4d-standard")
        expect(picked_vm.vcpus).to eq(32)
        expect(picked_vm.boot_image).to eq(Config.github_ubuntu_2204_x64_gce_image)
      end

      it "keeps it on metal when alien runners are disabled for the project" do
        project.set_ff_no_alien_runners(true)
        picked_vm = nx.pick_vm
        expect(picked_vm.location_id).to eq(Location::GITHUB_RUNNERS_ID)
        expect(picked_vm.nics.map(&:private_subnet_id)).not_to include(gcp_runner_subnet.id)
      end
    end

    it "draws GCP for a runner the ratio flag sends to alien clouds" do
      runner.update(label: "ubicloud-premium-8")
      project.set_ff_aws_alien_runners_ratio(1.0)
      enable_gcp_spill
      project.set_ff_gcp_alien_runners_ratio(1.0)
      LocationCredentialGcp.create_with_id(gcp_location, project_id: "runner-gcp", service_account_email: "runner@runner-gcp.iam.gserviceaccount.com", credentials_json: "{}")
      expect(runner.spill_over_set?).to be(false)
      expect(nx.pick_vm.location_id).to eq(gcp_location.id)
    end

    it "uses metal vms if alien runners are disabled for the project" do
      project.set_ff_no_alien_runners(true)
      project.set_ff_aws_alien_runners_ratio(1.0)
      runner.incr_spill_over
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("standard")
      expect(picked_vm.location_id).to eq(Location::GITHUB_RUNNERS_ID)
    end

    it "uses metal vms if alien runners are disabled for the repository, ignoring the case of its name" do
      project.set_ff_no_alien_runner_repositories([runner.repository_name.upcase])
      project.set_ff_aws_alien_runners_ratio(1.0)
      runner.incr_spill_over
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("standard")
      expect(picked_vm.location_id).to eq(Location::GITHUB_RUNNERS_ID)
    end

    it "uses alien vms if alien runners are disabled only for other repositories" do
      project.set_ff_no_alien_runner_repositories(["other-repo"])
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("m8a")
      expect(picked_vm.location_id).to eq(location.id)
    end

    it "uses metal vms if the installation is US only" do
      installation.update(allocator_preferences: {"location_filter" => [Location::LEASEWEB_WDC02_ID]})
      project.set_ff_aws_alien_runners_ratio(1.0)
      runner.incr_spill_over
      picked_vm = nx.pick_vm
      expect(picked_vm.family).to eq("standard")
      expect(picked_vm.location_id).to eq(Location::GITHUB_RUNNERS_ID)
    end

    it "uses the pool vm if spilled over by hand and alien runners are disabled for the project" do
      installation.update(allocator_preferences: {})
      pool = VmPool.create(size: 2, vm_size: "standard-4", boot_image: "github-ubuntu-2404", location_id: Location::GITHUB_RUNNERS_ID, storage_size_gib: 150, arch: "x64")
      vm = create_vm(pool_id: pool.id, display_state: "running")
      project.set_ff_no_alien_runners(true)
      runner.incr_spill_over
      picked_vm = nx.pick_vm
      expect(picked_vm.id).to eq(vm.id)
    end

    it "creates a private subnet for the alien vms of the installation" do
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "a", zone_id: "euc1-az2")
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az3")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      # Ubid and IPv6 generation also call random_number, so only the VPC range draw is stubbed.
      allow(SecureRandom).to receive(:random_number).and_call_original
      expect(SecureRandom).to receive(:random_number).with(1..255).and_return(42)
      expect(installation).to receive(:lock!).with(:no_key_update).and_call_original

      picked_vm = nx.pick_vm
      ps = picked_vm.private_subnets.first
      expect(installation.private_subnets.map(&:id)).to eq([ps.id])
      expect(ps).to have_attributes(location_id: location.id, project_id: vm.project_id)
      expect(ps.net4.to_s).to eq("10.42.0.0/17")
      expect(ps.private_subnet_aws_resource.aws_subnets_dataset.order(:ipv4_cidr).map { it.ipv4_cidr.to_s }).to eq(["10.42.0.0/20", "10.42.16.0/20"])
    end

    it "places alien vms in the private subnet of the installation in the location" do
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      other_installation = GithubInstallation.create(installation_id: 456, project_id: project.id, name: "other", type: "Organization")
      other_installation.add_private_subnet(Prog::Vnet::SubnetNexus.assemble(vm.project_id, location_id: location.id).subject)
      installation.add_private_subnet(Prog::Vnet::SubnetNexus.assemble(vm.project_id).subject)
      ps = Prog::Vnet::SubnetNexus.assemble(vm.project_id, location_id: location.id).subject
      installation.add_private_subnet(ps)
      expect(installation).not_to receive(:lock!)

      picked_vm = nil
      expect { picked_vm = nx.pick_vm }.not_to change(PrivateSubnet, :count)
      expect(picked_vm.private_subnets.map(&:id)).to eq([ps.id])
    end

    it "places alien vms in the private subnet another runner of the installation created while waiting for the lock" do
      runner.incr_spill_over
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
      LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
      ps = Prog::Vnet::SubnetNexus.assemble(vm.project_id, location_id: location.id).subject
      expect(installation).to receive(:lock!).with(:no_key_update).and_wrap_original do |original, *args|
        installation.add_private_subnet(ps)
        original.call(*args)
      end

      picked_vm = nil
      expect { picked_vm = nx.pick_vm }.not_to change(PrivateSubnet, :count)
      expect(picked_vm.private_subnets.map(&:id)).to eq([ps.id])
    end

    describe "while the private subnet of the installation is being destroyed" do
      let(:installation_ps) do
        location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
        LocationCredentialAws.create(access_key: "test-access-key", secret_key: "test-secret-key") { it.id = location.id }
        LocationAz.create(location_id: location.id, az: "b", zone_id: "euc1-az1")
        Prog::Vnet::SubnetNexus.assemble(vm.project_id, location_id: location.id).subject
      end

      before do
        runner.incr_spill_over
        installation.add_private_subnet(installation_ps)
        expect(Config).to receive(:github_runner_aws_location_id).and_return(installation_ps.location_id)
      end

      it "places alien vms in a dedicated private subnet when destroy is set" do
        installation_ps.incr_destroy

        ps = nx.pick_vm.private_subnets.first
        expect(ps.net4.netmask.prefix_len).to eq(28)
        expect(installation.private_subnets_dataset.select_map(Sequel[:private_subnet][:id])).to eq([installation_ps.id])
      end

      it "places alien vms in a dedicated private subnet when destroying is set" do
        installation_ps.incr_destroying

        ps = nx.pick_vm.private_subnets.first
        expect(ps.net4.netmask.prefix_len).to eq(28)
        expect(installation.private_subnets_dataset.select_map(Sequel[:private_subnet][:id])).to eq([installation_ps.id])
      end
    end
  end

  describe "#draw_gcp_spill?" do
    before do
      runner.update(label: "ubicloud-premium-8")
      enable_gcp_spill
    end

    it "draws GCP for a premium label runner when the random number hits the ratio" do
      expect(nx).to receive(:rand).and_return(0.049)
      expect(nx.draw_gcp_spill?).to be(true)
    end

    it "draws AWS when the random number misses the ratio" do
      expect(nx).to receive(:rand).and_return(0.05)
      expect(nx.draw_gcp_spill?).to be(false)
    end

    it "draws for a standard label runner of an installation without premium" do
      installation.update(allocator_preferences: {})
      runner.update(label: "ubicloud-standard-16-ubuntu-2604")
      expect(installation.premium_runner_enabled?).to be(false)
      expect(nx).to receive(:rand).and_return(0)
      expect(nx.draw_gcp_spill?).to be(true)
    end

    {
      "an arm64 runner" => -> { runner.update(label: "ubicloud-standard-8-arm") },
      "a runner below 8 vCPUs" => -> { runner.update(label: "ubicloud-premium-4") },
      "a repository that needs KVM" => -> { project.set_ff_kvm_alien_runner_repositories([runner.repository_name]) },
      "a project without a GCP ratio" => -> { project.set_ff_gcp_alien_runners_ratio(nil) },
      "a missing GCP runner location" => -> { allow(Config).to receive(:github_runner_gcp_location_id).and_return(nil) },
      "a missing GCP runner subnet" => -> { allow(Config).to receive(:github_runner_gcp_private_subnet_id).and_return(nil) },
    }.each do |label, setup|
      it "does not draw for #{label}" do
        instance_exec(&setup)
        expect(nx).not_to receive(:rand)
        expect(nx).not_to be_draw_gcp_spill
      end
    end
  end

  describe ".update_billing_record" do
    it "not updates billing record if the runner is destroyed before it's ready" do
      runner.update(ready_at: nil)
      expect(nx.update_billing_record).to be_nil
      expect(BillingRecord.count).to eq(0)
      expect(runner.reload.completed_at).to be_nil
    end

    it "not updates billing record if the runner does not pick a job" do
      runner.update(ready_at: now, job_id: nil)
      expect(nx.update_billing_record).to be_nil
      expect(BillingRecord.count).to eq(0)
    end

    it "creates new billing record when no daily record" do
      runner.update(ready_at: now - 5 * 60)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(runner.reload.completed_at).to eq(now)
    end

    it "bills from the job start when the runner waited for a job" do
      runner.update(created_at: now - 12 * 60, ready_at: now - 10 * 60, job_id: 123, job_started_at: Time.utc(2026, 2, 5, 18, 55))
      expect { nx.update_billing_record }
        .to change { runner_duration("pickup").fetch("sum") }.by(a_value_within(0.001).of(5 * 60))
        .and change { runner_duration("wait").fetch("sum") }.by(a_value_within(0.001).of(7 * 60))
        .and change { runner_duration("job").fetch("sum") }.by(a_value_within(0.001).of(5 * 60))

      expect(BillingRecord[resource_id: installation.id].amount).to eq(5)
    end

    it "records a zero pickup when the job started before the runner was ready" do
      runner.update(created_at: now - 12 * 60, ready_at: now - 10 * 60, job_id: 123, job_started_at: Time.utc(2026, 2, 5, 18, 49))
      expect { nx.update_billing_record }
        .to change { runner_duration("pickup").fetch("+Inf") }.by(1)
        .and change { runner_duration("pickup").fetch("sum") }.by(0)
        .and change { runner_duration("wait").fetch("sum") }.by(a_value_within(0.001).of(60))
        .and change { runner_duration("job").fetch("sum") }.by(a_value_within(0.001).of(10 * 60))

      expect(BillingRecord[resource_id: installation.id].amount).to eq(10)
    end

    it "bills from ready_at when the job has no started_at" do
      runner.update(ready_at: now - 10 * 60, job_started_at: nil)
      nx.update_billing_record

      expect(BillingRecord[resource_id: installation.id].amount).to eq(10)
    end

    it "uses separate billing rate for arm64 runners" do
      runner.update(label: "ubicloud-arm", ready_at: now - 5 * 60)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("standard-2-arm")
      expect(runner.billed_vm_size).to eq("standard-2-arm")
    end

    it "uses the premium billing rate for upgraded runners" do
      vm.update(family: "premium")
      runner.update(label: "ubicloud-standard-2", ready_at: now - 5 * 60)

      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("premium-2")
      expect(runner.billed_vm_size).to eq("premium-2")
    end

    it "uses the original billing rate for runners who were upgraded for free based on runner creation time" do
      vm.update(family: "premium")
      runner.update(label: "ubicloud-standard-2", ready_at: now - 5 * 60, created_at: now - 100)
      project.set_ff_free_runner_upgrade_until(now - 50).reload
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("standard-2")
      expect(runner.billed_vm_size).to eq("standard-2")
    end

    it "uses standard billing rate and records the AWS minutes for alien runners of installations without premium runners" do
      installation.update(allocator_preferences: {})
      runner.update(label: "ubicloud-standard-2", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8i")
      expect(vm.location.aws?).to be(true)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("standard-2")
      expect(br.resource_tags).to eq({"aws_standard_minutes" => 5})
      expect(runner.billed_vm_size).to eq("standard-2")
    end

    it "uses premium billing rate for alien runners on m8a" do
      runner.update(label: "ubicloud-premium-2", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8a")
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.billing_rate["resource_family"]).to eq("premium-2")
      expect(br.resource_tags).to eq({"aws_premium_minutes" => 5})
      expect(runner.billed_vm_size).to eq("premium-2")
    end

    it "uses premium billing rate for alien runners on m7a" do
      runner.update(label: "ubicloud-premium-2", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m7a")
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.billing_rate["resource_family"]).to eq("premium-2")
      expect(br.resource_tags).to eq({"aws_premium_minutes" => 5})
      expect(runner.billed_vm_size).to eq("premium-2")
    end

    it "uses standard billing rate and records the AWS minutes under the premium label family for alien premium runners on m8i" do
      runner.update(label: "ubicloud-premium-2", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8i")
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.billing_rate["resource_family"]).to eq("standard-2")
      expect(br.resource_tags).to eq({"aws_premium_minutes" => 5})
    end

    it "records the AWS minutes under premium for x64 alien runners of installations with premium runners enabled" do
      installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"]})
      runner.update(label: "ubicloud-standard-2", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m7a")
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.billing_rate["resource_family"]).to eq("premium-2")
      expect(br.resource_tags).to eq({"aws_premium_minutes" => 5})
    end

    it "records the AWS minutes under standard for arm64 alien runners of installations with premium runners enabled" do
      installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"]})
      runner.update(label: "ubicloud-arm", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8g")
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.billing_rate["resource_family"]).to eq("standard-2-arm")
      expect(br.resource_tags).to eq({"aws_standard_minutes" => 5})
    end

    it "bills 30 vCPUs for alien runners running on 32 vCPU instances" do
      runner.update(label: "ubicloud-standard-30", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8i", vcpus: 32)
      expect(vm.location.aws?).to be(true)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("standard-30")
      expect(runner.billed_vm_size).to eq("standard-30")
    end

    it "bills 30 premium vCPUs for alien runners running on 32 vCPU m8a instances" do
      runner.update(label: "ubicloud-premium-30", ready_at: now - 5 * 60)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8a", vcpus: 32)
      nx.update_billing_record

      expect(BillingRecord[resource_id: installation.id].billing_rate["resource_family"]).to eq("premium-30")
      expect(runner.billed_vm_size).to eq("premium-30")
    end

    it "uses standard billing rate for runners on gcp" do
      runner.update(label: "ubicloud-standard-4", ready_at: now - 5 * 60)
      vm.update(location_id: gcp_location.id, family: "c4d-standard", vcpus: 4)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.duration(now, now)).to eq(1)
      expect(br.billing_rate["resource_family"]).to eq("standard-4")
      expect(br.resource_tags).to eq({"gcp_premium_minutes" => 5})
      expect(runner.billed_vm_size).to eq("standard-4")
    end

    it "uses separate billing rate for arm64 runners on gcp" do
      runner.update(label: "ubicloud-standard-4-arm", ready_at: now - 5 * 60)
      vm.update(location_id: gcp_location.id, family: "c4a-standard", vcpus: 4, arch: "arm64")
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      br = BillingRecord[resource_id: installation.id]
      expect(br.amount).to eq(5)
      expect(br.billing_rate["resource_family"]).to eq("standard-4-arm")
      expect(br.resource_tags).to eq({"gcp_standard_minutes" => 5})
      expect(runner.billed_vm_size).to eq("standard-4-arm")
    end

    it "uses the label's vm size for runners on gcp during a free upgrade" do
      runner.update(label: "ubicloud-premium-4", ready_at: now - 5 * 60, created_at: now - 100)
      project.set_ff_free_runner_upgrade_until(now - 50).reload
      vm.update(location_id: gcp_location.id, family: "c4d-standard", vcpus: 4)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      expect(BillingRecord[resource_id: installation.id].billing_rate["resource_family"]).to eq("premium-4")
      expect(runner.billed_vm_size).to eq("premium-4")
    end

    it "uses standard billing rate for premium labels on gcp" do
      runner.update(label: "ubicloud-premium-4", ready_at: now - 5 * 60)
      vm.update(location_id: gcp_location.id, family: "c4d-standard", vcpus: 4)
      expect(BillingRecord).to receive(:create).and_call_original
      nx.update_billing_record

      expect(BillingRecord[resource_id: installation.id].billing_rate["resource_family"]).to eq("standard-4")
      expect(runner.billed_vm_size).to eq("standard-4")
    end

    it "updates the amount of existing billing record" do
      runner.update(ready_at: now - 5 * 60)

      expect(BillingRecord).to receive(:create).and_call_original
      # Create a record
      nx.update_billing_record

      expect { nx.update_billing_record }
        .to change { BillingRecord[resource_id: installation.id].amount }.from(5).to(10)
    end

    it "adds the AWS minutes of alien runners to the existing billing record" do
      runner.update(label: "ubicloud-standard-2", ready_at: now - 5 * 60)
      nx.update_billing_record

      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      vm.update(location_id: location.id, family: "m8i")
      expect { nx.update_billing_record }
        .to change { BillingRecord[resource_id: installation.id].amount }.from(5).to(10)
        .and change { BillingRecord[resource_id: installation.id].resource_tags }.from({}).to({"aws_premium_minutes" => 5})

      nx.update_billing_record
      expect(BillingRecord[resource_id: installation.id].resource_tags).to eq({"aws_premium_minutes" => 10})
    end

    it "aggregates billing records by repository when the feature flag is enabled" do
      project.set_ff_github_billing_by_repository(true)
      repository = GithubRepository.create(name: "ubicloud/test-repo", installation_id: installation.id)
      runner.update(repository_id: repository.id, ready_at: now - 5 * 60)

      expect { nx.update_billing_record }
        .to change { BillingRecord.where(resource_id: repository.id).count }.from(0).to(1)

      expect { nx.update_billing_record }
        .to change { BillingRecord[resource_id: repository.id].amount }.from(5).to(10)

      expect(BillingRecord.where(resource_id: installation.id).count).to eq(0)
      expect(BillingRecord[resource_id: repository.id].resource_name).to eq("Daily Usage 2026-02-05 (test-repo)")
    end

    it "create a new record for a new day" do
      today = Time.now
      tomorrow = today + 24 * 60 * 60
      expect(Time).to receive(:now).and_return(today)
      expect(runner).to receive(:ready_at).and_return(today - 5 * 60).twice
      expect(BillingRecord).to receive(:create).and_call_original
      # Create today record
      nx.update_billing_record

      expect(Time).to receive(:now).and_return(tomorrow).at_least(:once)
      expect(runner).to receive(:ready_at).and_return(tomorrow - 5 * 60).at_least(:once)
      expect(BillingRecord).to receive(:create).and_call_original
      # Create tomorrow record
      expect { nx.update_billing_record }
        .to change { BillingRecord.where(resource_id: installation.id).count }.from(1).to(2)

      expect(BillingRecord.where(resource_id: installation.id).map(&:amount)).to eq([5, 5])
    end

    it "tries 3 times and creates single billing record" do
      runner.update(ready_at: now - 5 * 60)
      expect(BillingRecord).to receive(:create).and_raise(Sequel::Postgres::ExclusionConstraintViolation).exactly(3)
      expect(BillingRecord).to receive(:create).and_call_original

      expect {
        3.times { nx.update_billing_record }
      }.to change { BillingRecord.where(resource_id: installation.id).count }.from(0).to(1)
    end

    it "tries 4 times and fails" do
      runner.update(ready_at: now - 5 * 60)
      expect(BillingRecord).to receive(:create).and_raise(Sequel::Postgres::ExclusionConstraintViolation).at_least(:once)

      expect {
        4.times { nx.update_billing_record }
      }.to raise_error(Sequel::Postgres::ExclusionConstraintViolation)
    end
  end

  describe "#before_destroy" do
    it "finalizes billing records and register deadline" do
      expect(nx).to receive(:register_deadline)
      expect(nx).to receive(:update_billing_record)
      nx.before_destroy
    end
  end

  describe "#transaction_around_run?" do
    it "is false only for the wait label" do
      expect(nx.transaction_around_run?).to be true
      runner.strand.update(label: "wait")
      expect(nx.transaction_around_run?).to be false
    end
  end

  describe "#start" do
    it "hops to wait_concurrency_limit if there is no capacity" do
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
      expect(project).to receive(:active?).and_return(true)

      expect { nx.start }.to hop("wait_concurrency_limit")
    end

    it "hops to wait_allocation_slot if there is capacity" do
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(true)
      expect(project).to receive(:active?).and_return(true)

      expect { nx.start }.to hop("wait_allocation_slot")
    end

    it "hops to wait_concurrency_limit if the runner would put a hard limited project over its quota" do
      project.set_ff_hard_runner_concurrency_limit(true)
      project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpu"]["id"], value: 6)
      described_class.assemble(installation, repository_name: "test-repo", label: "ubicloud-standard-4").update(label: "wait")

      expect { nx.start }.to hop("wait_concurrency_limit")
    end

    it "hops to apply_custom_label_quota if there is capacity and the label is a custom label" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 0)
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(true)
      expect(project).to receive(:active?).and_return(true)
      expect(runner).to receive(:actual_label).and_return("custom-label-1")

      expect { nx.start }.to hop("apply_custom_label_quota")
    end

    it "pops if the project is not active" do
      expect(project).to receive(:active?).and_return(false)

      expect { nx.start }.to exit({"msg" => "Could not provision a runner for inactive project"})
      expect(GithubRunner[runner.id]).to be_nil
      expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(1)
    end
  end

  describe "#wait_concurrency_limit" do
    def admissions(decision)
      control_plane_metric(:runner_admissions_total, decision:)
    end

    before do
      [
        [Location::GITHUB_RUNNERS_ID, "x64", "standard"],
        [Location::GITHUB_RUNNERS_ID, "x64", "premium"],
        [Location::GITHUB_RUNNERS_ID, "arm64", "standard"],
      ].each do |location_id, arch, family|
        create_vm_host(location_id:, arch:, family:, total_cores: 16, used_cores: 16)
      end
    end

    it "hops to allocate_vm when the spill over semaphore is set manually" do
      runner.incr_spill_over
      expect(project).not_to receive(:quota_available?)
      expect { nx.wait_concurrency_limit }.to hop("allocate_vm")
    end

    it "waits if the spill over semaphore is set manually and alien runners are disabled for the project" do
      runner.incr_spill_over
      project.set_ff_no_alien_runners(true)
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
      expect { nx.wait_concurrency_limit }.to nap
    end

    it "hops to wait_allocation_slot when customer concurrency limit frees up" do
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(true)
      expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
      expect(nx.concurrency_limited).to be_nil
    end

    it "marks a runner over its installation's concurrency limit as concurrency limited" do
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false).twice
      expect { nx.wait_concurrency_limit }.to nap
      expect(nx.concurrency_limited).to be(true)
      expect { nx.wait_concurrency_limit }.to nap
      expect(nx.concurrency_limited).to be(true)
    end

    it "hops to apply_custom_label_quota when the label is a custom label" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 0)
      expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(true)
      expect(runner).to receive(:actual_label).and_return("custom-label-1")

      expect { nx.wait_concurrency_limit }.to hop("apply_custom_label_quota")
    end

    context "when standard runner" do
      it "waits if standard utilization is high" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60).and change { admissions("high_utilization") }.by(1)
      end

      it "allocates without spilling over if standard utilization is below 90" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        runner.update(created_at: now - 40)
        project.set_ff_spill_to_alien_runners(true)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 14)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.spill_over_set?).to be(false)
      end

      it "waits if reputation is limited" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        project.update(reputation: "limited")
        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60).and change { admissions("limited_reputation") }.by(1)
      end

      it "waits if the project has a hard concurrency limit" do
        project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpu"]["id"], value: 2)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        project.set_ff_hard_runner_concurrency_limit(true)
        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60).and change { admissions("hard_concurrency_limit") }.by(1)
      end

      it "waits until the spill threshold if utilization is high and spill over enabled but not waited enough" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 9.5)

        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(21).and change { admissions("high_utilization") }.by(1)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not wait longer than usual if the spill threshold is far away" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(Config).to receive(:github_runner_aws_spill_threshold_seconds).and_return(300)
        project.set_ff_spill_to_alien_runners(true)

        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60)
      end

      it "waits if utilization is high, spill over enabled, and waited enough but spill vcpus limit exceeded" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(true)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 40)
        expect(Config).to receive(:github_runner_aws_spill_vcpu_capacity).and_return(10)
        create_aws_vm(vcpus: 16)

        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60).and change { admissions("spill_capacity_exceeded") }.by(1)
        expect(runner.spill_over_set?).to be(false)
      end

      it "waits if utilization is high, spill over enabled, and waited enough but spill installation limit exceeded" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(true)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 40)
        expect(Config).to receive(:github_runner_aws_spill_installation_capacity).and_return(1)
        add_aws_vpc(GithubInstallation.create(installation_id: 456, project_id: project.id, name: "other", type: "Organization"))

        expect { nx.wait_concurrency_limit }.to nap
        expect(runner.spill_over_set?).to be(false)
      end

      it "allocates without counting installations if utilization is high, spill over enabled, waited enough, and the installation already has an AWS VPC" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(true)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 40)
        expect(Config).not_to receive(:github_runner_aws_spill_installation_capacity)
        add_aws_vpc(installation)

        expect { nx.wait_concurrency_limit }.to hop("allocate_vm")
        expect(runner.spill_over_set?).to be(true)
      end

      it "waits if utilization is high, spill over enabled, and waited enough but customer's own alien quota is exceeded" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(false)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 40)

        expect(nx).to receive(:rand).with(30..90).and_return(60)
        expect { nx.wait_concurrency_limit }.to nap(60)
        expect(runner.spill_over_set?).to be(false)
      end

      it "allocates if utilization is high but spill over enabled and waited enough" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(true)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(created_at: now - 40)

        expect { nx.wait_concurrency_limit }.to hop("allocate_vm").and change { admissions("spilled_over") }.by(1)
        expect(runner.spill_over_set?).to be(true)
      end

      it "spills over 30 vCPU runners" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuAws", 0).and_return(true)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(label: "ubicloud-standard-30", created_at: now - 40)

        expect { nx.wait_concurrency_limit }.to hop("allocate_vm")
        expect(runner.spill_over_set?).to be(true)
      end

      it "does not spill over 60 vCPU runners" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        project.set_ff_spill_to_alien_runners(true)
        runner.update(label: "ubicloud-standard-60", created_at: now - 40)

        expect { nx.wait_concurrency_limit }.to nap
        expect(runner.spill_over_set?).to be(false)
      end

      it "waits if utilization is high and alien runners are disabled for the project" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        project.set_ff_spill_to_alien_runners(true)
        project.set_ff_no_alien_runners(true)
        runner.update(created_at: now - 40)

        expect { nx.wait_concurrency_limit }.to nap
        expect(runner.spill_over_set?).to be(false)
      end

      it "allocates if standard utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot").and change { admissions("low_utilization") }.by(1)
      end

      it "waits if standard utilization is high in github-runners although other locations have capacity" do
        create_vm_host(location_id: Location::HETZNER_FSN1_ID, arch: "x64", family: "standard", total_cores: 16, used_cores: 0)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect { nx.wait_concurrency_limit }.to nap
      end

      it "allocates if standard utilization is low in the installation's locations" do
        installation.update(allocator_preferences: {"location_filter" => [Location::LEASEWEB_WDC02_ID]})
        create_vm_host(location_id: Location::LEASEWEB_WDC02_ID, arch: "x64", family: "standard", total_cores: 16, used_cores: 8)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
      end

      it "waits if hugepage utilization is high although core utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost.where(arch: "x64", family: "standard").update(used_cores: 8, used_hugepages_1g: 350)
        expect { nx.wait_concurrency_limit }.to nap
      end

      it "ignores hosts that don't report their cores or hugepages yet" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost.where(arch: "x64", family: "standard").update(used_cores: 8)
        create_vm_host(location_id: Location::GITHUB_RUNNERS_ID, arch: "x64", family: "standard", total_cores: 0, used_cores: 0, total_hugepages_1g: 0, used_hugepages_1g: 0)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
      end

      it "hops to apply_custom_label_quota if standard utilization is low and the label is a custom label" do
        GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 0)
        expect(runner).to receive(:actual_label).and_return("custom-label-1")
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("apply_custom_label_quota")
      end
    end

    context "when transparent premium runner" do
      before { installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"]}) }

      it "waits if premium and standard utilizations are high" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect { nx.wait_concurrency_limit }.to nap
      end

      it "allocates if standard utilization is high but premium utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "premium"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(false)
      end

      it "allocates with upgrade if premium utilization is below 90" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "premium"].update(used_cores: 14)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(false)
      end

      it "allocates without upgrade if premium utilization is high but standard utilization is below 90" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 14)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(true)
      end

      it "allocates without upgrade if premium utilization is high but standard utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(true)
      end

      it "allocates arm64 runners without checking premium utilization" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuArm", 0).and_return(false)
        runner.update(label: "ubicloud-standard-4-arm")
        VmHost[arch: "arm64"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
      end

      it "checks the arm alien quota when spilling over an arm64 runner" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuArm", 0).and_return(false)
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpuArmAws", 0).and_return(true)
        runner.update(label: "ubicloud-standard-16-arm", created_at: now - 40)
        project.set_ff_spill_to_alien_runners(true)

        expect { nx.wait_concurrency_limit }.to hop("allocate_vm")
        expect(runner.spill_over_set?).to be(true)
      end
    end

    context "when explicit premium runner" do
      before { runner.update(label: "ubicloud-premium-4") }

      it "waits if premium and standard utilizations are high" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect { nx.wait_concurrency_limit }.to nap
      end

      it "allocates if premium utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "premium"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
      end

      it "allocates without spilling over if premium utilization is below 90" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        runner.update(created_at: now - 40)
        project.set_ff_spill_to_alien_runners(true)
        VmHost[arch: "x64", family: "premium"].update(used_cores: 14)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.spill_over_set?).to be(false)
      end

      it "waits if premium utilization is high but standard utilization is low" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost[arch: "x64", family: "standard"].update(used_cores: 8)
        expect { nx.wait_concurrency_limit }.to nap
      end
    end

    context "when free premium runner" do
      before { project.set_ff_free_runner_upgrade_until(Time.now + 100).reload }

      it "waits if premium and standard utilizations are high" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        expect { nx.wait_concurrency_limit }.to nap
      end

      it "allocates if premium utilization is low than 50" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost.where(arch: "x64").update(used_cores: 4)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(false)
      end

      it "allocates without upgrade if premium utilization is higher than 50" do
        expect(project).to receive(:quota_available?).with("GithubRunnerVCpu", 0).and_return(false)
        VmHost.where(arch: "x64").update(used_cores: 10)
        expect { nx.wait_concurrency_limit }.to hop("wait_allocation_slot")
        expect(runner.not_upgrade_premium_set?).to be(true)
      end
    end
  end

  describe "#apply_custom_label_quota" do
    it "hops to wait_allocation_slot if custom label exists and has concurrency limit available" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 0)
      expect(runner).to receive(:actual_label).and_return("custom-label-1").twice
      expect(runner).to receive(:installation_id).and_return(installation.id).twice
      expect { nx.apply_custom_label_quota }.to hop("wait_allocation_slot")
    end

    it "hops to wait_allocation_slot if custom label exists and concurrency limit is not set" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4")
      expect(runner).to receive(:actual_label).and_return("custom-label-1")
      expect(runner).to receive(:installation_id).and_return(installation.id)
      expect { nx.apply_custom_label_quota }.to hop("wait_allocation_slot")
    end

    it "naps if custom label exists and concurrency limit is not available" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 10)
      expect(runner).to receive(:actual_label).and_return("custom-label-1").exactly(3).times
      expect(runner).to receive(:installation_id).and_return(installation.id).exactly(3).times
      expect(Clog).to receive(:emit).with("hit custom label concurrency limit", instance_of(Hash)).and_call_original
      expect { nx.apply_custom_label_quota }.to nap
    end
  end

  describe "#wait_allocation_slot" do
    before do
      allow(Config).to receive(:github_runner_allocation_slots).and_return(4)
    end

    it "hops to allocate_vm without counting vms if the limit is disabled" do
      allow(Config).to receive(:github_runner_allocation_slots).and_return(0)
      expect(Vm).not_to receive(:where)
      expect { nx.wait_allocation_slot }.to hop("allocate_vm")
    end

    it "hops to allocate_vm if a new runner fits into half of the slots" do
      expect { nx.wait_allocation_slot }.to hop("allocate_vm")
    end

    it "only counts unallocated vms of the same arch in the runner location" do
      create_vm(location_id: Location::GITHUB_RUNNERS_ID, arch: "arm64", name: "arm-vm")
      create_vm(location_id: Location::HETZNER_FSN1_ID, name: "other-location-vm")
      create_vm(location_id: Location::GITHUB_RUNNERS_ID, vm_host_id: create_vm_host.id, name: "allocated-vm")
      expect { nx.wait_allocation_slot }.to hop("allocate_vm")
    end

    it "lets runners use more slots the longer they wait" do
      2.times { create_vm(location_id: Location::GITHUB_RUNNERS_ID, name: "queued-vm-#{it}") }
      expect { nx.wait_allocation_slot }.to nap
      runner.update(created_at: now - 1800)
      expect { nx.wait_allocation_slot }.to nap
      runner.update(created_at: now - 3600)
      expect { nx.wait_allocation_slot }.to hop("allocate_vm")
    end

    it "naps for a fixed interval regardless of waiting time" do
      runner.update(created_at: now - 3600)
      4.times { create_vm(location_id: Location::GITHUB_RUNNERS_ID, name: "queued-vm-#{it}") }
      expect(nx).to receive(:rand).with(20..40).and_return(30)
      expect { nx.wait_allocation_slot }.to nap(30)
    end
  end

  describe "#allocate_vm" do
    it "picks vm and hops" do
      picked_vm = create_vm(name: "picked-vm")
      expect(nx).to receive(:pick_vm).and_return(picked_vm)
      expect(Clog).to receive(:emit).with("runner_allocated", instance_of(Hash)).and_call_original
      expect { nx.allocate_vm }.to hop("wait_vm").and change { runner_duration("allocation").fetch("+Inf") }.by(1)
      expect(runner.vm_id).to eq(picked_vm.id)
      expect(runner.location_id).to eq(picked_vm.location_id)
      expect(runner.allocated_at).to eq(now)
      expect(picked_vm.name).to eq(runner.ubid)
    end

    it "records the allocation of a concurrency limited runner as concurrency limited" do
      nx.concurrency_limited = true
      expect(nx).to receive(:pick_vm).and_return(create_vm(name: "picked-vm"))
      expect { nx.allocate_vm }.to hop("wait_vm").and change { runner_duration("allocation", concurrency_limited: "true").fetch("+Inf") }.by(1)
    end

    it "destroys the runner without allocating a vm if the project has hit spending cutoff" do
      project.update(cutoff_at: now)
      expect { nx.allocate_vm }.to nap(0)
      expect(runner.reload.destroy_set?).to be(true)
    end
  end

  describe "#wait_vm" do
    before { project.set_ff_early_jit_registration(true) }

    context "when a runner waits for metal capacity" do
      before do
        project.set_ff_early_jit_registration(false)
        runner.update(label: "ubicloud-standard-16")
        vm.update(allocated_at: nil, provisioned_at: nil, created_at: now - 46)
        Strand.create_with_id(vm, prog: "Vm::Metal::Nexus", label: "start")
        vm.incr_waiting_for_capacity
      end

      it "destroys the metal vm and spills over to aws" do
        ps = PrivateSubnet.create(name: "runner-subnet", location_id: Location::GITHUB_RUNNERS_ID, net4: "10.0.0.0/28", net6: "fd10::/64", project_id: vm.project_id)
        fw = Firewall.create(name: "runner-fw", location_id: Location::GITHUB_RUNNERS_ID, project_id: vm.project_id)
        fw.associate_with_private_subnet(ps, apply_firewalls: false)
        Nic.create(private_subnet_id: ps.id, vm_id: vm.id, name: "runner-nic", mac: "00:00:00:00:00:01", private_ipv4: "10.0.0.2/32", private_ipv6: "fd10::2/128", state: "active")
        Strand.create_with_id(ps, prog: "Vnet::SubnetNexus", label: "wait")

        expect { nx.wait_vm }.to hop("allocate_vm")
        expect(runner.reload.vm_id).to be_nil
        expect(runner.location_id).to be_nil
        expect(runner.allocated_at).to be_nil
        expect(runner.spill_over_set?).to be(true)
        expect(vm.reload.destroy_set?).to be(true)
        expect(ps.destroy_set?).to be(true)
        expect(fw).not_to exist
      end

      it "spills over 30 vCPU runners" do
        runner.update(label: "ubicloud-standard-30")

        expect { nx.wait_vm }.to hop("allocate_vm")
        expect(runner.reload.spill_over_set?).to be(true)
      end

      it "spills over small runners" do
        runner.update(label: "ubicloud-standard-2")
        expect { nx.wait_vm }.to hop("allocate_vm")
        expect(runner.reload.spill_over_set?).to be(true)
      end

      it "spills over small arm64 runners" do
        runner.update(label: "ubicloud-standard-2-arm")
        expect { nx.wait_vm }.to hop("allocate_vm")
        expect(runner.reload.spill_over_set?).to be(true)
      end

      it "does not spill over 60 vCPU runners" do
        runner.update(label: "ubicloud-standard-60")
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over runners that are not on metal" do
        vm.update(location_id: Location::HETZNER_FSN1_ID)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the vm is allocated" do
        vm.update(allocated_at: now)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the metal allocator has not run out of capacity" do
        vm.semaphores_dataset.delete
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the vm has not waited enough" do
        vm.update(created_at: now - 45)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "keeps waiting for metal capacity if alien runners are disabled for the project" do
        project.set_ff_no_alien_runners(true)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the customer's alien quota is exceeded" do
        project.update(reputation: "limited")
        location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
        expect(Config).to receive(:github_runner_aws_location_id).at_least(:once).and_return(location.id)
        aws_vm = create_vm(location_id: location.id)
        aws_runner = GithubRunner.create(installation_id: installation.id, vm_id: aws_vm.id, location_id: location.id, repository_name: "test-repo", label: "ubicloud-standard-30")
        Strand.create_with_id(aws_runner, prog: "Github::GithubRunnerNexus", label: "wait")

        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the runner would put a hard limited project over its alien quota" do
        project.set_ff_hard_runner_concurrency_limit(true)
        project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpuAws"]["id"], value: 8)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the spill vcpus limit is exceeded" do
        expect(Config).to receive(:github_runner_aws_spill_vcpu_capacity).and_return(10)
        create_aws_vm(vcpus: 16)
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "does not spill over if the spill installation limit is exceeded" do
        expect(Config).to receive(:github_runner_aws_spill_installation_capacity).and_return(1)
        add_aws_vpc(GithubInstallation.create(installation_id: 456, project_id: project.id, name: "other", type: "Organization"))
        expect { nx.wait_vm }.to nap(10)
        expect(runner.spill_over_set?).to be(false)
      end

      it "spills over without counting installations if the installation already has an AWS VPC" do
        expect(Config).not_to receive(:github_runner_aws_spill_installation_capacity)
        add_aws_vpc(installation)
        expect { nx.wait_vm }.to hop("allocate_vm")
        expect(runner.reload.spill_over_set?).to be(true)
      end
    end

    it "does not generate the jit config if the feature flag is not enabled" do
      project.set_ff_early_jit_registration(false)
      vm.update(allocated_at: now)
      expect(client).not_to receive(:post)
      expect { nx.wait_vm }.to nap(10)
    end

    it "naps until the vm prog schedules it if the vm is not allocated yet" do
      vm.update(allocated_at: nil, provisioned_at: nil)
      expect(client).not_to receive(:post)
      expect { nx.wait_vm }.to nap(10)
    end

    it "generates the jit config and naps if the vm is allocated but not provisioned yet" do
      vm.update(allocated_at: now)
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label])).and_return({runner: {id: 123456}, encoded_jit_config: "AABBCC$"})
      expect { nx.wait_vm }.to nap(10)
      expect(runner.runner_id).to eq(123456)
      expect(runner.encoded_jit_config).to eq("AABBCC$")
    end

    it "does not generate the jit config again if it is already generated" do
      vm.update(allocated_at: now)
      runner.update(encoded_jit_config: "AABBCC$")
      expect(client).not_to receive(:post)
      expect { nx.wait_vm }.to nap(10)
    end

    it "generates the jit config and hops if it was not generated before the vm became ready" do
      vm.update(allocated_at: now, provisioned_at: now)
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label])).and_return({runner: {id: 123456}, encoded_jit_config: "AABBCC$"})
      expect { nx.wait_vm }.to hop("setup_environment")
      expect(runner.encoded_jit_config).to eq("AABBCC$")
    end

    it "hops if vm is ready" do
      vm.update(allocated_at: now, provisioned_at: now)
      runner.update(encoded_jit_config: "AABBCC$")
      expect { nx.wait_vm }.to hop("setup_environment")
    end

    context "when a metal vm is not sshable yet" do
      before do
        runner.update(encoded_jit_config: "AABBCC$")
        vm.update(vm_host_id: create_vm_host.id, allocated_at: now - 8 * 60, provisioned_at: nil)
      end

      it "replaces the runner when the host serial log shows a known kernel boot bug" do
        expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("match\n")
        expect { nx.wait_vm }.to nap(0)
        expect(nx.boot_bug_checked).to be true
        expect(runner.spare_runner_provisioned_set?(cached: false)).to be true
        expect(runner.destroy_set?(cached: false)).to be true
      end

      it "does not replace a spare runner on a known kernel boot bug" do
        runner.incr_spare_runner
        expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("match\n")
        expect { nx.wait_vm }.to nap(10)
        expect(GithubRunner.count).to eq(1)
        expect(runner.destroy_set?(cached: false)).to be false
      end

      it "destroys a runner that already has a spare on a known kernel boot bug" do
        runner.incr_spare_runner_provisioned
        expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("match\n")
        expect { nx.wait_vm }.to nap(0)
        expect(GithubRunner.count).to eq(1)
        expect(runner.destroy_set?(cached: false)).to be true
      end

      it "checks the host serial log only once and keeps waiting for a spare runner when it is not a known kernel boot bug" do
        runner.incr_spare_runner
        expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).once.and_return("")
        expect { nx.wait_vm }.to nap(10)
        expect(nx.boot_bug_checked).to be true
        expect(runner.destroy_set?(cached: false)).to be false
        expect { nx.wait_vm }.to nap(10)
      end

      it "replaces the runner when checking the host serial log fails" do
        expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_raise(Errno::ECONNREFUSED)
        expect { nx.wait_vm }.to nap(0)
        expect(nx.boot_bug_checked).to be true
        expect(runner.reload.spare_runner_provisioned_set?(cached: false)).to be true
        expect(runner.destroy_set?(cached: false)).to be true
      end

      it "does not check the host before the vm has been unsshable for 7 minutes" do
        vm.update(allocated_at: now - 6 * 60)
        expect(vm.vm_host.sshable).not_to receive(:_cmd)
        expect { nx.wait_vm }.to nap(10)
        expect(nx.boot_bug_checked).to be_nil
      end

      it "does not check the host for a vm that is not on a metal host" do
        vm.update(vm_host_id: nil, allocated_at: now - 6 * 60)
        expect { nx.wait_vm }.to nap(10)
        expect(nx.boot_bug_checked).to be_nil
      end
    end

    it "replaces the runner when the vm does not become healthy in time" do
      runner.update(encoded_jit_config: "AABBCC$")
      vm.update(allocated_at: now - 8 * 60, provisioned_at: nil)
      expect { nx.wait_vm }.to nap(0)
      expect(GithubRunner.count).to eq(2)
      expect(runner.reload.spare_runner_provisioned_set?(cached: false)).to be true
      expect(runner.destroy_set?(cached: false)).to be true
      expect(GithubRunner.exclude(id: runner.id).first.spare_runner_set?(cached: false)).to be true
    end

    it "destroys an unhealthy runner on cutoff without provisioning a spare" do
      runner.update(encoded_jit_config: "AABBCC$")
      project.update(cutoff_at: now)
      vm.update(allocated_at: now - 8 * 60, provisioned_at: nil)
      expect { nx.wait_vm }.to nap(0)
      expect(GithubRunner.count).to eq(1)
      expect(runner.reload.spare_runner_provisioned_set?(cached: false)).to be false
      expect(runner.destroy_set?(cached: false)).to be true
    end

    it "destroys an unhealthy runner that already has a spare without provisioning another" do
      runner.update(encoded_jit_config: "AABBCC$")
      runner.incr_spare_runner_provisioned
      vm.update(allocated_at: now - 8 * 60, provisioned_at: nil)
      expect { nx.wait_vm }.to nap(0)
      expect(GithubRunner.count).to eq(1)
      expect(runner.destroy_set?(cached: false)).to be true
    end

    it "does not replace a runner that is already a spare" do
      runner.update(encoded_jit_config: "AABBCC$")
      runner.incr_spare_runner
      vm.update(allocated_at: now - 8 * 60, provisioned_at: nil)
      expect { nx.wait_vm }.to nap(10)
      expect(GithubRunner.count).to eq(1)
      expect(runner.destroy_set?(cached: false)).to be false
    end

    it "does not count time waiting for vm capacity as an unhealthy vm" do
      runner.update(encoded_jit_config: "AABBCC$", allocated_at: now - 11 * 60)
      vm.update(allocated_at: now - 2 * 60, provisioned_at: nil)
      expect { nx.wait_vm }.to nap(10)
      expect(GithubRunner.count).to eq(1)
      expect(runner.destroy_set?(cached: false)).to be false
    end

    it "deregisters the runner and naps if the generate request fails due to 'already exists with the same name' error" do
      vm.update(allocated_at: now)
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate)
        .and_yield({runners: [{name: runner.ubid.to_s, id: 123}]}, instance_double(Sawyer::Response, data: {runners: []}))
        .and_return({runners: [{name: runner.ubid.to_s, id: 123}]})
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123")
      expect(Clog).to receive(:emit).with("Deregistering runner because it already exists", instance_of(Array)).and_call_original
      expect { nx.wait_vm }.to nap(5)
    end

    it "fails if the generate request fails due to 'already exists with the same name' error but couldn't find the runner" do
      vm.update(allocated_at: now)
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate).and_return({runners: []})
      expect(client).not_to receive(:delete)
      expect { nx.wait_vm }.to raise_error RuntimeError, "BUG: Failed with runner already exists error but couldn't find it"
    end

    it "fails if the generate request fails due to 'Octokit::Conflict' but it's not already exists error" do
      vm.update(allocated_at: now)
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Another issue"}))
      expect { nx.wait_vm }.to raise_error Octokit::Conflict
    end

    it "handles common GitHub API errors during generation" do
      vm.update(allocated_at: now)
      expect(client).to receive(:post).and_raise(Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}))
      expect { nx.wait_vm }.to nap(0)
        .and change { Page.active.count }.by(1)
      expect(runner.destroy_set?).to be(true)
    end
  end

  describe ".setup_info" do
    it "returns setup info with vm pool ubid" do
      vm_host = create_vm_host(total_cores: 4, used_cores: 4, data_center: "FSN1-DC8")
      pool = VmPool.create(size: 1, vm_size: "standard-2", location_id: Location::GITHUB_RUNNERS_ID, boot_image: "github-ubuntu-2204", storage_size_gib: 86)
      vm.update(pool_id: pool.id, vm_host_id: vm_host.id)

      expect(nx.setup_info[:detail]).to eq("Name: #{runner.ubid}\nLabel: ubicloud-standard-4\nVM Family: standard\nArch: x64\nImage: github-ubuntu-2204\nVM Host: #{vm_host.ubid}\nVM Pool: #{pool.ubid}\nLocation: hetzner-fsn1\nDatacenter: FSN1-DC8\nProject: #{project.ubid}\nConsole URL: http://localhost:9292/project/#{project.ubid}/github")
    end

    it "returns setup info without vm host" do
      vm.update(vm_host_id: nil)

      expect(nx.setup_info[:detail]).to eq("Name: #{runner.ubid}\nLabel: ubicloud-standard-4\nVM Family: standard\nArch: x64\nImage: github-ubuntu-2204\nVM Host: \nVM Pool: \nLocation: \nDatacenter: \nProject: #{project.ubid}\nConsole URL: http://localhost:9292/project/#{project.ubid}/github")
    end
  end

  describe "#setup_environment" do
    before do
      vm.update(vm_host_id: create_vm_host(data_center: "FSN1-DC8").id)
      allow(Config).to receive(:clover_runtime_token_secret).and_return("1")
    end

    it "hops to register_runner" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ #{vm.vm_host.ubid}\\\\nVM\\ Pool:\\ \\\\nLocation:\\ hetzner-fsn1\\\\nDatacenter:\\ FSN1-DC8\\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "hops to start_runner when the jit config is already generated" do
      runner.update(encoded_jit_config: "AABBCC$")
      installation.update(use_docker_mirror: false, cache_enabled: false)
      expect(vm.sshable).to receive(:_cmd)
      expect { nx.setup_environment }.to hop("start_runner")
    end

    it "hops to register_runner with after enabling transparent cache" do
      installation.update(use_docker_mirror: false, cache_enabled: true)
      expect(vm).to receive(:nics).and_return([instance_double(Nic, private_ipv4: NetAddr::IPv4Net.parse("10.0.0.1/32"), is_management: false)]).at_least(:once)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ #{vm.vm_host.ubid}\\\\nVM\\ Pool:\\ \\\\nLocation:\\ hetzner-fsn1\\\\nDatacenter:\\ FSN1-DC8\\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "CUSTOM_ACTIONS_CACHE_URL=http://"10.0.0.1":51123/random_token/" | sudo tee -a /etc/environment > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "resolves the transparent cache domain to the vm on aws" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      location = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      ps = PrivateSubnet.create(name: "runner-subnet", location_id: location.id, net4: "10.0.0.0/26", net6: "fd10:9b0b:6b4b:8fbb::/64", state: "waiting", project_id: vm.project_id)
      Nic.create(private_subnet_id: ps.id, private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fbb::/79", name: "runner-nic", state: "active", vm_id: vm.id)
      vm.update(location_id: location.id, vm_host_id: nil)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ \\\\nVM\\ Pool:\\ \\\\nLocation:\\ \\\\nDatacenter:\\ \\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
        echo 10.0.0.5" ubicloudhostplaceholder.blob.core.windows.net" | sudo tee -a /etc/hosts > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "resolves the transparent cache domain to the vm on gcp" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      ps = PrivateSubnet.create(name: "runner-subnet", location_id: gcp_location.id, net4: "10.0.0.0/26", net6: "fd10:9b0b:6b4b:8fbb::/64", state: "waiting", project_id: vm.project_id)
      Nic.create(private_subnet_id: ps.id, private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fbb::/79", name: "runner-nic", state: "active", vm_id: vm.id)
      vm.update(location_id: gcp_location.id, vm_host_id: nil)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ \\\\nVM\\ Pool:\\ \\\\nLocation:\\ \\\\nDatacenter:\\ \\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
        echo 10.0.0.5" ubicloudhostplaceholder.blob.core.windows.net" | sudo tee -a /etc/hosts > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "hops to register_runner with cache proxy replacement" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      project.set_ff_cache_proxy_download_url({"x64" => "https://example.com/cache-proxy-x64.tar.gz", "arm64" => "https://example.com/cache-proxy-arm64.tar.gz"})
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ #{vm.vm_host.ubid}\\\\nVM\\ Pool:\\ \\\\nLocation:\\ hetzner-fsn1\\\\nDatacenter:\\ FSN1-DC8\\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
        sudo systemctl stop cache-proxy.service
        curl --globoff --disallow-username-in-url -fsSL -o /tmp/cache-proxy.tar.gz https://example.com/cache-proxy-x64.tar.gz
        sudo tar xzf /tmp/cache-proxy.tar.gz -C /usr/local/share/cache-proxy
        sudo systemctl start cache-proxy.service
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "installs the metrics writer when the project enables runner metrics" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      project.set_ff_github_runner_metrics(true)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ #{vm.vm_host.ubid}\\\\nVM\\ Pool:\\ \\\\nLocation:\\ hetzner-fsn1\\\\nDatacenter:\\ FSN1-DC8\\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
        #{GithubRunnerMetrics.install_command(metal: true).chomp}
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "installs the metrics writer with a ring file on non-metal runners when the project enables runner metrics" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      project.set_ff_github_runner_metrics(true)
      ps = PrivateSubnet.create(name: "runner-subnet", location_id: gcp_location.id, net4: "10.0.0.0/26", net6: "fd10:9b0b:6b4b:8fbb::/64", state: "waiting", project_id: vm.project_id)
      Nic.create(private_subnet_id: ps.id, private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fbb::/79", name: "runner-nic", state: "active", vm_id: vm.id)
      vm.update(location_id: gcp_location.id, vm_host_id: nil)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ \\\\nVM\\ Pool:\\ \\\\nLocation:\\ \\\\nDatacenter:\\ \\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
        echo 10.0.0.5" ubicloudhostplaceholder.blob.core.windows.net" | sudo tee -a /etc/hosts > /dev/null
        #{GithubRunnerMetrics.install_command(metal: false).chomp}
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "does not replace cache proxy if arch url is not set" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      project.set_ff_cache_proxy_download_url({"arm64" => "https://example.com/cache-proxy-arm64.tar.gz"})
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ #{vm.vm_host.ubid}\\\\nVM\\ Pool:\\ \\\\nLocation:\\ hetzner-fsn1\\\\nDatacenter:\\ FSN1-DC8\\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "hops to register_runner without a vm host" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      vm.update(vm_host_id: nil)
      expect(vm.sshable).to receive(:_cmd).with("bash", stdin: <<~COMMAND, log: :on_error)
        set -ueo pipefail
        jq '. += ['\\{\\"group\\":\\"Ubicloud\\ Managed\\ Runner\\",\\"detail\\":\\"Name:\\ #{runner.ubid}\\\\nLabel:\\ ubicloud-standard-4\\\\nVM\\ Family:\\ standard\\\\nArch:\\ x64\\\\nImage:\\ github-ubuntu-2204\\\\nVM\\ Host:\\ \\\\nVM\\ Pool:\\ \\\\nLocation:\\ \\\\nDatacenter:\\ \\\\nProject:\\ #{project.ubid}\\\\nConsole\\ URL:\\ http://localhost:9292/project/#{project.ubid}/github\\"\\}']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null
        echo "UBICLOUD_RUNTIME_TOKEN="#{vm.runtime_token}"
        UBICLOUD_CACHE_URL="http://localhost:9292"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
      COMMAND

      expect { nx.setup_environment }.to hop("register_runner")
    end

    it "provisions a spare runner and destroys the runner on a known kernel boot bug" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      expect(vm.sshable).to receive(:_cmd).with("bash", any_args).and_raise(Errno::EHOSTUNREACH)
      expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("match\n")
      expect { nx.setup_environment }.to nap(0)
      expect(runner.spare_runner_provisioned_set?(cached: false)).to be true
      expect(runner.destroy_set?(cached: false)).to be true
      expect(GithubRunner.exclude(id: runner.id).where(installation_id: installation.id, label: runner.label).count).to eq 1
    end

    it "reraises a connection error that is not a known kernel boot bug" do
      installation.update(use_docker_mirror: false, cache_enabled: false)
      expect(vm.sshable).to receive(:_cmd).with("bash", any_args).and_raise(Errno::ECONNREFUSED)
      expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("")
      expect { nx.setup_environment }.to raise_error(Errno::ECONNREFUSED)
      expect(runner.destroy_set?(cached: false)).to be false
    end
  end

  describe "#known_kernel_boot_bug?" do
    before { vm.update(vm_host_id: create_vm_host.id) }

    it "is false when the vm has no host" do
      vm.update(vm_host_id: nil)
      expect(nx.known_kernel_boot_bug?).to be false
    end

    it "is true when the serial log shows a known bug" do
      expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("match\n")
      expect(nx.known_kernel_boot_bug?).to be true
    end

    it "is false when the serial log does not show a known bug" do
      expect(vm.vm_host.sshable).to receive(:_cmd).with(boot_bug_grep).and_return("")
      expect(nx.known_kernel_boot_bug?).to be false
    end

    it "has signatures matching the known serial log lines" do
      re = Regexp.new(described_class::KNOWN_KERNEL_BOOT_BUG_SIGNATURES.join("|"))
      expect(re).to match("[    3.912345] EXT4-fs error (device vda1): ext4_mb_generate_buddy:1217: group 729, block bitmap and bg descriptor inconsistent: 32510 vs 32511 free clusters")
      expect(re).to match("[    4.070436] kernel BUG at arch/x86/kernel/alternative.c:2564!")
      expect(re).to match("EFI stub: WARNING: Decompression failed: ZSTD-compressed data is corrupt")
      expect(re).to match("EFI stub: ERROR: Failed to decompress kernel")
      expect(re).to match("[FAILED] Failed to start cloud-init-main.service - Cloud-init: Single Process.")
    end

    it "matches the GRUB initrdless boot line only when it is the last line of the serial log" do
      grub_lines = "Loading Linux 6.14.0-1017-azure ...\r\nGRUB_FORCE_PARTUUID set, attempting initrdless boot.\r\n"
      # Run grep -z, since its "$" anchors at end of file, unlike Ruby's
      grep = ->(serial_log) { Open3.capture2("grep", "-qszE", described_class::KNOWN_KERNEL_BOOT_BUG_SIGNATURES.join("|"), stdin_data: serial_log)[1].success? }
      expect(grep.call(grub_lines)).to be true
      expect(grep.call(grub_lines + "[    0.000000] Linux version 6.14.0-1017-azure\r\n")).to be false
    end
  end

  describe "#register_runner" do
    it "registers runner hops" do
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.label])).and_return({runner: {id: 123}, encoded_jit_config: "AABBCC$"})
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "AABBCC$", log: :on_error)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect { nx.register_runner }.to hop("wait").and change { runner_duration("registration").fetch("+Inf") }.by(1)
      expect(runner.runner_id).to eq(123)
      expect(runner.ready_at).to eq(now)
    end

    it "deletes the runner if the generate request fails due to 'already exists with the same name' error and the runner script does not start yet." do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate)
        .and_yield({runners: [{name: runner.ubid.to_s, id: 123}]}, instance_double(Sawyer::Response, data: {runners: []}))
        .and_return({runners: [{name: runner.ubid.to_s, id: 123}]})
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("dead")
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123")
      expect(Clog).to receive(:emit).with("Deregistering runner because it already exists", instance_of(Array)).and_call_original
      expect { nx.register_runner }.to nap(5)
    end

    it "hops to wait if the generate request fails due to 'already exists with the same name' error and the runner script is running" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate)
        .and_yield({runners: [{name: runner.ubid.to_s, id: 123}]}, instance_double(Sawyer::Response, data: {runners: []}))
        .and_return({runners: [{name: runner.ubid.to_s, id: 123}]})
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")
      expect { nx.register_runner }.to hop("wait")
      expect(runner.runner_id).to eq(123)
      expect(runner.ready_at).to eq(now)
    end

    it "fails if the generate request fails due to 'already exists with the same name' error but couldn't find the runner" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate).and_return({runners: []})
      expect(client).not_to receive(:delete)
      expect { nx.register_runner }.to raise_error RuntimeError, "BUG: Failed with runner already exists error but couldn't find it"
    end

    it "fails if the generate request fails due to 'Octokit::Conflict' but it's not already exists error" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Another issue"}))
      expect { nx.register_runner }.to raise_error Octokit::Conflict
    end

    it "destroys the runner if the generate request fails due to 'Octokit::NotFound'" do
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s)).and_raise(Octokit::NotFound.new({status: 404}))
      expect(Clog).to receive(:emit).with("Repository not found", {repository_not_found: {installation_ubid: runner.installation.ubid, label: runner.label, repository_name: runner.repository_name}}).and_call_original
      expect { nx.register_runner }.to nap(0)
      expect(runner.destroy_set?).to be(true)
    end

    it "fails without a log if the ssh error doesn't match" do
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.label])).and_return({runner: {id: 123}, encoded_jit_config: "AABBCC$"})
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "AABBCC$", log: :on_error).and_raise Sshable::SshError.new("command", "", "unknown command", 123, nil)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect(Clog).not_to receive(:emit).with("Failed to start runner script").and_call_original
      expect { nx.register_runner }.to raise_error Sshable::SshError
    end

    it "handles common GitHub API errors during registration" do
      expect(client).to receive(:post).and_raise(Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}))
      expect { nx.register_runner }.to nap(0)
        .and change { Page.active.count }.by(1)
      expect(runner.destroy_set?).to be(true)
    end

    it "handles rate limits during the already-exists runners lookup" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate).and_raise(Octokit::TooManyRequests.new({body: "API rate limit exceeded"}))
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 300))
      expect { nx.register_runner }.to nap(300)
      expect(Page.from_tag_parts("GithubRateLimitExceeded", installation.ubid)).not_to be_nil
    end

    it "handles rate limits when deleting an already existing runner" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate)
        .and_yield({runners: [{name: runner.ubid.to_s, id: 123}]}, instance_double(Sawyer::Response, data: {runners: []}))
        .and_return({runners: [{name: runner.ubid.to_s, id: 123}]})
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("dead")
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123").and_raise(Octokit::TooManyRequests.new({body: "API rate limit exceeded"}))
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 300))
      expect { nx.register_runner }.to nap(300)
      expect(Page.from_tag_parts("GithubRateLimitExceeded", installation.ubid)).not_to be_nil
    end
  end

  describe "#generate_jit_config" do
    it "handles rate limits during the already-exists runners lookup" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate).and_raise(Octokit::TooManyRequests.new({body: "API rate limit exceeded"}))
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 300))
      expect { nx.generate_jit_config }.to nap(300)
      expect(Page.from_tag_parts("GithubRateLimitExceeded", installation.ubid)).not_to be_nil
    end

    it "handles rate limits when deleting an already existing runner" do
      expect(client).to receive(:post)
        .with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label]))
        .and_raise(Octokit::Conflict.new({body: "409 - Already exists - A runner with the name *** already exists."}))
      expect(client).to receive(:paginate)
        .and_yield({runners: [{name: runner.ubid.to_s, id: 123}]}, instance_double(Sawyer::Response, data: {runners: []}))
        .and_return({runners: [{name: runner.ubid.to_s, id: 123}]})
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123").and_raise(Octokit::TooManyRequests.new({body: "API rate limit exceeded"}))
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 300))
      expect { nx.generate_jit_config }.to nap(300)
      expect(Page.from_tag_parts("GithubRateLimitExceeded", installation.ubid)).not_to be_nil
    end
  end

  describe "#start_runner" do
    before { vm.update(allocated_at: now) }

    it "starts the runner script with the stored jit config and hops" do
      runner.update(encoded_jit_config: "AABBCC$")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "AABBCC$", log: :on_error)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect { nx.start_runner }.to hop("wait")
      expect(runner.ready_at).to eq(now)
      expect(runner.encoded_jit_config).to be_nil
    end

    it "hops to register_runner if there is no jit config" do
      expect(vm.sshable).not_to receive(:_cmd)
      expect { nx.start_runner }.to hop("register_runner")
    end

    it "does not regenerate the jit config if the vm was allocated recently after a long capacity wait" do
      runner.update(encoded_jit_config: "AABBCC$", allocated_at: now - 2 * 60 * 60)
      expect(client).not_to receive(:delete)
      expect(client).not_to receive(:post)
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "AABBCC$", log: :on_error)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect { nx.start_runner }.to hop("wait")
    end

    it "regenerates the jit config if it may have expired" do
      runner.update(encoded_jit_config: "OLD$", allocated_at: now - 20 * 60)
      vm.update(allocated_at: now - 20 * 60)
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123")
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label])).and_return({runner: {id: 456}, encoded_jit_config: "NEW$"})
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "NEW$", log: :on_error)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect { nx.start_runner }.to hop("wait")
      expect(runner.runner_id).to eq(456)
      expect(runner.ready_at).to eq(now)
      expect(runner.encoded_jit_config).to be_nil
    end

    it "tolerates an already removed runner while regenerating the jit config" do
      runner.update(encoded_jit_config: "OLD$", allocated_at: now - 20 * 60)
      vm.update(allocated_at: now - 20 * 60)
      expect(client).to receive(:delete).with("/repos/#{runner.repository_name}/actions/runners/123").and_raise(Octokit::NotFound.new({status: 404}))
      expect(client).to receive(:post).with(/.*generate-jitconfig/, hash_including(name: runner.ubid.to_s, labels: [runner.actual_label])).and_return({runner: {id: 456}, encoded_jit_config: "NEW$"})
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "NEW$", log: :on_error)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect { nx.start_runner }.to hop("wait")
      expect(runner.runner_id).to eq(456)
    end

    it "fails without a log if the ssh error doesn't match" do
      runner.update(encoded_jit_config: "AABBCC$")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, stdin: "AABBCC$", log: :on_error).and_raise Sshable::SshError.new("command", "", "unknown command", 123, nil)
        sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
        sudo systemctl start runner-script.service
      COMMAND
      expect(Clog).not_to receive(:emit).with("Failed to start runner script").and_call_original
      expect { nx.start_runner }.to raise_error Sshable::SshError
    end
  end

  describe "#rescue_common_github_api_errors" do
    it "naps until rate limit resets and creates a page when rate limited" do
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 300))
      refresh_frame(nx, new_values: {"deadline_target" => "wait", "deadline_at" => (now - 5 * 60).to_s})
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "API rate limit exceeded"}) } }.to nap(300)
        .and change { Page.count }.by(1)
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 10 * 60)
      expect(Page.first).to have_attributes(
        summary: "GitHub API rate limit exceeded for installation #{installation.ubid}",
        tag: Page.generate_tag(["GithubRateLimitExceeded", installation.ubid]),
        severity: "info",
        resource_id: installation.id,
      )
    end

    it "naps at least 30 seconds even if rate limit resets sooner" do
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 5))
      nx.incr_destroying
      refresh_frame(nx, new_values: {"deadline_target" => nil, "deadline_at" => (now - 5 * 60).to_s})
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "API rate limit exceeded"}) } }.to nap(30)
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 15 * 60)
    end

    it "destroys the runner if the rate limit reset is more than 10 minutes away while provisioning" do
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 11 * 60))
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "API rate limit exceeded"}) } }.to nap
        .and change { Page.active.count }.by(1)
      expect(runner.destroy_set?).to be(true)
    end

    it "skips the deregistration if the rate limit reset is more than 15 minutes away while destroying" do
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 0, limit: 5000, resets_at: now + 16 * 60))
      nx.incr_destroying
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "API rate limit exceeded"}) } }.to nap
        .and change { Page.count }.by(1)
      expect(runner.skip_deregistration_set?).to be(true)
    end

    it "skips the deregistration if the installation is suspended while destroying" do
      nx.incr_destroying
      expect { nx.rescue_common_github_api_errors { raise Octokit::InstallationSuspended.new({body: "This installation has been suspended"}) } }.to nap(0)
      expect(runner.skip_deregistration_set?).to be(true)
      expect(runner.destroy_set?).to be(false)
    end

    it "destroys the runner without deregistration if the installation is suspended while provisioning" do
      expect { nx.rescue_common_github_api_errors { raise Octokit::InstallationSuspended.new({body: "This installation has been suspended"}) } }.to nap(0)
      expect(runner.skip_deregistration_set?).to be(true)
      expect(runner.destroy_set?).to be(true)
    end

    def add_github_user(email)
      Account.create(email:).tap do |account|
        account.add_project(project)
        AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Project:github"])
      end
    end

    it "destroys the runner and emails project users if self-hosted runners are disabled" do
      add_github_user("github-user@example.com")
      add_github_user("another-github-user@example.com")
      Account.create(email: "billing-only@example.com").tap do |account|
        account.add_project(project)
        AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Project:billing"])
      end

      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and change { Mail::TestMailer.deliveries.length }.from(0).to(1)
      expect(runner.destroy_set?).to be(true)
      mail = Mail::TestMailer.deliveries.last
      expect(mail.to).to contain_exactly("github-user@example.com", "another-github-user@example.com")
      expect(mail.subject).to eq("Action Required: Couldn't provision Ubicloud runners for the \"test-repo\" repository")
      expect(mail.html_part.body).to include("Repository level self-hosted runners are disabled on this repository.")
      expect(Page.first).to have_attributes(tag: Page.generate_tag(["GithubSelfHostRunnersDisabled", installation.ubid]), resource_id: installation.id, severity: "info")
    end

    it "destroys the runner and emails project users if GitHub Actions are disabled" do
      add_github_user("github-user@example.com")
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "GitHub Actions is disabled on this repository"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and change { Mail::TestMailer.deliveries.length }.from(0).to(1)
      expect(runner.destroy_set?).to be(true)
      expect(Mail::TestMailer.deliveries.last.html_part.body).to include("GitHub Actions is disabled on this repository.")
      expect(Page.first).to have_attributes(tag: Page.generate_tag(["GithubActionsDisabled", installation.ubid]), resource_id: installation.id)
    end

    it "destroys the runner and emails project users if IP allowlist is enabled" do
      add_github_user("github-user@example.com")
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "your IP address is not permitted to access this resource"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and change { Mail::TestMailer.deliveries.length }.from(0).to(1)
      expect(runner.destroy_set?).to be(true)
      expect(Mail::TestMailer.deliveries.last.html_part.body).to include("your organization has an IP allow list enabled")
      expect(Page.first).to have_attributes(tag: Page.generate_tag(["GithubIPAllowlistEnabled", installation.ubid]), resource_id: installation.id)
    end

    it "destroys the runner and emails project users if resource not accessible by integration" do
      add_github_user("github-user@example.com")
      repo = GithubRepository.create(name: "test-repo", installation_id: runner.installation_id)
      runner.update(repository_id: repo.id)
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Resource not accessible by integration"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and change { Mail::TestMailer.deliveries.length }.from(0).to(1)
      expect(runner.destroy_set?).to be(true)
      expect(Mail::TestMailer.deliveries.last.html_part.body).to include("Resource not accessible by integration.")
      expect(Page.first).to have_attributes(tag: Page.generate_tag(["GithubResourceNotAccessible", installation.ubid, repo.ubid]), resource_id: repo.id)
    end

    it "does not send a duplicate email when an active page already exists" do
      add_github_user("github-user@example.com")
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and change { Mail::TestMailer.deliveries.length }.from(0).to(1)

      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}) } }.to nap(0)
        .and not_change { Page.count }
        .and not_change { Mail::TestMailer.deliveries.length }
    end

    it "creates the page but sends no email when no project user has the github permission" do
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Repository level self-hosted runners are disabled"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
        .and not_change { Mail::TestMailer.deliveries.length }
      expect(runner.destroy_set?).to be(true)
    end

    it "destroys the runner without a page or email if the runner group is full" do
      expect(client).not_to receive(:get)
      expect { nx.rescue_common_github_api_errors { raise Octokit::UnprocessableEntity.new({body: "Runner group 1 has reached max limit of 10000 runners."}) } }.to nap(0)
        .and not_change { Page.count }
        .and not_change { Mail::TestMailer.deliveries.length }
      expect(runner.destroy_set?).to be(true)
    end

    it "destroys the runner if TooManyRequests is raised with a self-hosted runners disabled message" do
      expect(client).not_to receive(:rate_limit)
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "Repository level self-hosted runners are disabled"}) } }.to nap(0)
        .and change { Page.count }.from(0).to(1)
      expect(runner.destroy_set?).to be(true)
    end

    def secondary_rate_limit_error(status: 429, headers: {}, body: "<!DOCTYPE html><html><body>Too many requests</body></html>")
      Octokit::Error.from_response({method: :post, url: "https://api.github.com/repos/test-repo/actions/runners/generate-jitconfig", status:, response_headers: Faraday::Utils::Headers.new(headers), body:})
    end

    it "naps and extends the deadline without a page if the secondary rate limit is exceeded" do
      expect(client).not_to receive(:rate_limit)
      expect(nx).to receive(:rand).with(30).and_return(7)
      refresh_frame(nx, new_values: {"deadline_target" => "wait", "deadline_at" => (now + 60).to_s})
      expect { nx.rescue_common_github_api_errors { raise secondary_rate_limit_error } }.to nap(67)
        .and not_change { Page.count }
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 10 * 60)
      expect(runner.destroy_set?).to be(false)
    end

    it "honors the retry-after header if the secondary rate limit is exceeded while destroying" do
      expect(client).not_to receive(:rate_limit)
      expect(nx).to receive(:rand).with(30).and_return(7)
      nx.incr_destroying
      refresh_frame(nx, new_values: {"deadline_target" => nil, "deadline_at" => (now + 60).to_s})
      error = secondary_rate_limit_error(status: 403, headers: {"Retry-After" => "120"}, body: "You have exceeded a secondary rate limit")
      expect { nx.rescue_common_github_api_errors { raise error } }.to nap(127)
        .and not_change { Page.count }
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 15 * 60)
      expect(runner.skip_deregistration_set?).to be(false)
    end

    it "stops extending the deadline if the secondary rate limit lasts more than an hour" do
      refresh_frame(nx, new_values: {"deadline_target" => "wait", "deadline_at" => (now + 60).to_s, "deadline_start" => (now - 58 * 60).to_s})
      expect { nx.rescue_common_github_api_errors { raise secondary_rate_limit_error } }.to nap
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 2 * 60)
    end

    it "re-raises unexpected Octokit errors" do
      expect { nx.rescue_common_github_api_errors { raise Octokit::Error.new({body: "Unexpected error"}) } }.to raise_error Octokit::Error
    end

    it "re-raises TooManyRequests without a rate limit message" do
      expect(client).not_to receive(:rate_limit)
      expect { nx.rescue_common_github_api_errors { raise Octokit::TooManyRequests.new({body: "Something else"}) } }.to raise_error Octokit::TooManyRequests
    end
  end

  describe "#wait" do
    it "does not destroy runner if it does not pick a job in five minutes, and busy" do
      runner.update(ready_at: now - 6 * 60, job_id: nil)
      expect(client).to receive(:get).and_return({busy: true})
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")
      expect(nx).not_to receive(:register_deadline).with(nil, 7200, message: "finish destroying after not picking a job")

      expect { nx.wait }.to nap(60)
      expect(runner.destroy_set?).to be(false)
    end

    it "destroys runner if it does not pick a job in five minutes and not busy" do
      runner.update(ready_at: now - 6 * 60, job_id: nil)
      expect(client).to receive(:get).and_return({busy: false})
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")
      expect(nx).to receive(:register_deadline).twice
      expect(Clog).to receive(:emit).with("The runner did not pick a job", instance_of(GithubRunner)).and_call_original

      expect { nx.wait }.to nap(0)
      expect(runner.destroy_set?).to be(true)
    end

    it "destroys runner if it does not pick a job in five minutes and already deleted" do
      runner.update(ready_at: now - 6 * 60, job_id: nil)
      expect(client).to receive(:get).and_raise(Octokit::NotFound.new({status: 404}))
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")
      expect(nx).to receive(:register_deadline).twice
      expect(Clog).to receive(:emit).with("The runner did not pick a job", instance_of(GithubRunner)).and_call_original

      expect { nx.wait }.to nap(0)
      expect(runner.destroy_set?).to be(true)
    end

    it "does not destroy runner if it doesn not pick a job but two minutes not pass yet" do
      runner.update(ready_at: now - 60, job_id: nil)
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")

      expect { nx.wait }.to nap(60)
      expect(runner.destroy_set?).to be(false)
    end

    it "destroys the runner if the runner-script is succeeded" do
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("exited")

      expect { nx.wait }.to nap(15)
      expect(runner.destroy_set?).to be(true)
    end

    it "provisions a spare runner and destroys the current one if the runner-script is failed" do
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("failed")
      expect(runner).to receive(:provision_spare_runner)

      expect { nx.wait }.to nap(0)
      expect(runner.destroy_set?).to be(true)
    end

    it "provisions another spare if a spare runner-script fails" do
      runner.incr_spare_runner
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("failed")

      expect { nx.wait }.to nap(0)
      expect(runner.destroy_set?(cached: false)).to be(true)
      expect(GithubRunner.count).to eq(2)
      expect(runner.reload.spare_runner_provisioned_set?(cached: false)).to be true
    end

    it "naps for five minutes if the runner-script is running a job" do
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")

      expect { nx.wait }.to nap(300)
    end

    it "naps for a minute if the runner-script is running but has not picked a job" do
      runner.update(job_id: nil)
      expect(vm.sshable).to receive(:_cmd).with(described_class::RUNNER_SCRIPT_SUBSTATE_COMMAND).and_return("running")

      expect { nx.wait }.to nap(60)
    end

    it "raises ssh exception again for non-aws instance" do
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed"))

      expect { nx.wait }.to raise_error(Errno::ECONNRESET)
    end

    it "destroys runner on ssh exception if it does not pick a job in five minutes and not busy" do
      runner.update(ready_at: now - 6 * 60, job_id: nil)
      expect(client).to receive(:get).and_return({busy: false})
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed"))
      expect(nx).to receive(:register_deadline).twice
      expect(Clog).to receive(:emit).with("The runner did not pick a job", instance_of(GithubRunner)).and_call_original

      expect { nx.wait }.to nap(0)
      expect(runner.destroy_set?).to be(true)
    end

    it "raises ssh exception again if it does not pick a job in five minutes but busy" do
      runner.update(ready_at: now - 6 * 60, job_id: nil)
      expect(client).to receive(:get).and_return({busy: true})
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed"))

      expect { nx.wait }.to raise_error(Errno::ECONNRESET)
      expect(runner.destroy_set?).to be(false)
    end

    it "raises ssh exception again if it does not pick a job but five minutes not pass yet" do
      runner.update(ready_at: now - 60, job_id: nil)
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed"))

      expect { nx.wait }.to raise_error(Errno::ECONNRESET)
      expect(runner.destroy_set?).to be(false)
    end

    it "raises ssh exception again if aws instance not terminated due to interruption" do
      location_id = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true).id
      LocationCredentialAws.create_with_id(location_id, access_key: "key", secret_key: "secret")
      vm.update(location_id:)
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdefg")
      client = Aws::EC2::Client.new(stub_responses: true)
      expect(Aws::EC2::Client).to receive(:new).and_return(client).at_least(:once)
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed")).at_least(:once)

      client.stub_responses(:describe_instances, reservations: [{instances: [{state: {name: "terminated"}, state_reason: {code: "Client.UserInitiatedShutdown"}}]}])
      expect { nx.wait }.to raise_error(Errno::ECONNRESET)

      client.stub_responses(:describe_instances, reservations: [{instances: []}])
      expect { nx.wait }.to raise_error(Errno::ECONNRESET)

      client.stub_responses(:describe_instances, reservations: [])
      expect { nx.wait }.to raise_error(Errno::ECONNRESET)
    end

    it "logs when aws instance terminated due to interruption" do
      location_id = Location.create(name: "eu-central-1", provider: "aws", project_id: vm.project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true).id
      LocationCredentialAws.create_with_id(location_id, access_key: "key", secret_key: "secret")
      vm.update(location_id:)
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdefg")
      client = Aws::EC2::Client.new(stub_responses: true)
      expect(Aws::EC2::Client).to receive(:new).and_return(client)
      client.stub_responses(:describe_instances, reservations: [{instances: [{state: {name: "terminated"}, state_reason: {code: "Server.SpotInstanceTermination"}}]}])
      expect(vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNRESET.new("connection failed"))
      expect(Clog).to receive(:emit).with("Spot instance interrupted", instance_of(Array)).and_call_original
      expect { nx.wait }.to nap
      expect(runner.destroy_set?).to be(true)
    end
  end

  describe ".collect_final_telemetry" do
    before do
      vm.update(vm_host_id: create_vm_host(data_center: "FSN1-DC8").id)
    end

    it "collects vm logs but not serial.log if vm host is nil" do
      runner.update(job_id: nil)
      vm.update(vm_host_id: nil)
      expect(vm.sshable).to receive(:_cmd).with("journalctl -u runner-script -t 'run-withenv.sh' -t 'systemd' --no-pager | grep -Fv Started")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false)
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(%({"level":"ERROR","msg":"Request failed","error_type":"r2","function_name":"UploadChunk","status_code":500}\n))
      expect(Clog).to receive(:emit).with("Cache proxy error", {cache_proxy_error: {message: {"level" => "ERROR", "msg" => "Request failed", "error_type" => "r2", "function_name" => "UploadChunk", "status_code" => 500}, label: "ubicloud-standard-4", repository_name: "test-repo", conclusion: nil, vm_host_ubid: nil, data_center: nil}})

      nx.collect_final_telemetry
    end

    it "Logs journalctl, docker limits, and cache proxy log if workflow_job is not successful" do
      runner.update(conclusion: "failure")
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo ln /vm/#{vm.inhost_name}/serial.log /var/log/ubicloud/serials/#{runner.ubid}\\_serial.log", log: :on_error)
      expect(vm.sshable).to receive(:_cmd).with("journalctl -u runner-script -t 'run-withenv.sh' -t 'systemd' --no-pager | grep -Fv Started")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false)
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(%({"level":"ERROR","msg":"Request failed","error_type":"r2","function_name":"UploadChunk","status_code":500}\n))
      expect(Clog).to receive(:emit).with("Cache proxy error", {cache_proxy_error: {message: {"level" => "ERROR", "msg" => "Request failed", "error_type" => "r2", "function_name" => "UploadChunk", "status_code" => 500}, label: "ubicloud-standard-4", repository_name: "test-repo", conclusion: "failure", vm_host_ubid: vm.vm_host.ubid, data_center: "FSN1-DC8"}})

      nx.collect_final_telemetry
    end

    it "Logs journalctl, docker limits, and cache proxy log if workflow_job is nil" do
      runner.update(job_id: nil)
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo ln /vm/#{vm.inhost_name}/serial.log /var/log/ubicloud/serials/#{runner.ubid}\\_serial.log", log: :on_error)
      expect(vm.sshable).to receive(:_cmd).with("journalctl -u runner-script -t 'run-withenv.sh' -t 'systemd' --no-pager | grep -Fv Started")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false)
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(%({"level":"ERROR","msg":"Request failed","error_type":"r2","function_name":"UploadChunk","status_code":500}\n))

      expect(Clog).to receive(:emit).with("Cache proxy error", {cache_proxy_error: {message: {"level" => "ERROR", "msg" => "Request failed", "error_type" => "r2", "function_name" => "UploadChunk", "status_code" => 500}, label: "ubicloud-standard-4", repository_name: "test-repo", conclusion: nil, vm_host_ubid: vm.vm_host.ubid, data_center: "FSN1-DC8"}})

      nx.collect_final_telemetry
    end

    it "Logs docker limits and JSON cache proxy log if workflow_job is successful" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false)
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(<<~LOG)
        {"time":"2026-02-16T16:20:55.146469774Z","level":"ERROR","msg":"Request failed with unexpected status code","version":"0.7.0","error_type":"backend","function_name":"GetCacheEntry","status_code":500}
        {"time":"2026-02-16T16:20:55.730648373Z","level":"WARN","msg":"Retrying request","version":"0.7.0","error_type":"r2","retry_count":1,"max_retries":3,"error":"write tcp: connection reset by peer","status_code":0}

        invalid json line
      LOG

      [
        {"time" => "2026-02-16T16:20:55.146469774Z", "level" => "ERROR", "msg" => "Request failed with unexpected status code", "version" => "0.7.0", "error_type" => "backend", "function_name" => "GetCacheEntry", "status_code" => 500},
        {"time" => "2026-02-16T16:20:55.730648373Z", "level" => "WARN", "msg" => "Retrying request", "version" => "0.7.0", "error_type" => "r2", "retry_count" => 1, "max_retries" => 3, "error" => "write tcp: connection reset by peer", "status_code" => 0},
        "invalid json line",
      ].each do |message|
        expect(Clog).to receive(:emit).with("Cache proxy error", {cache_proxy_error: {message:, label: "ubicloud-standard-4", repository_name: "test-repo", conclusion: "success", vm_host_ubid: vm.vm_host.ubid, data_center: "FSN1-DC8"}})
      end

      nx.collect_final_telemetry
    end

    it "Logs docker limits and empty cache proxy log if workflow_job is successful" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false).and_return("docker-ratelimit-source: 192.168.1.1\nx-ratelimit-limit: 100;w=21600\nratelimit-limit: 100;w=21600\nx-ratelimit-remaining: 98;w=21600\nratelimit-remaining: 98;w=21600\n")
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(Clog).to receive(:emit).with("Remaining DockerHub rate limits", {dockerhub_rate_limits: {limit: 100, limit_window: 21600, remaining: 98, remaining_window: 21600, source: "192.168.1.1"}})
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return("")

      nx.collect_final_telemetry
    end

    it "Logs docker limits and nil cache proxy log if workflow_job is successful" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false).and_return("docker-ratelimit-source: 192.168.1.1\nx-ratelimit-limit: 100;w=21600\nratelimit-limit: 100;w=21600\nx-ratelimit-remaining: 98;w=21600\nratelimit-remaining: 98;w=21600\n")
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(Clog).to receive(:emit).with("Remaining DockerHub rate limits", {dockerhub_rate_limits: {limit: 100, limit_window: 21600, remaining: 98, remaining_window: 21600, source: "192.168.1.1"}})
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(nil)

      nx.collect_final_telemetry
    end

    it "Logs docker limits whatever the header order is, and without the source header" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false).and_return("ratelimit-remaining: 98;w=21600\nratelimit-limit: 100;w=21600\n")
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(Clog).to receive(:emit).with("Remaining DockerHub rate limits", {dockerhub_rate_limits: {limit: 100, limit_window: 21600, remaining: 98, remaining_window: 21600, source: nil}})
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false).and_return(nil)

      nx.collect_final_telemetry
    end

    it "logs a failure when the cache proxy log does not exist" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).with(<<~COMMAND, log: false)
        TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
        curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
      COMMAND
      expect(vm.sshable).to receive(:_cmd).with(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false)
        .and_raise(Sshable::SshError.new("test -f", "", "", 1, nil))
      expect(Clog).to receive(:emit).with("Failed to collect final telemetry", instance_of(GithubRunner)).and_call_original

      nx.collect_final_telemetry
    end

    it "doesn't fail if it failed due to Sshable::SshError" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).and_raise Sshable::SshError.new("bogus", "", "", nil, nil)
      expect(Clog).to receive(:emit).with("Failed to collect final telemetry", instance_of(GithubRunner)).and_call_original

      nx.collect_final_telemetry
    end

    it "doesn't fail if it failed due to Net::SSH::ConnectionTimeout" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).and_raise Net::SSH::ConnectionTimeout
      expect(Clog).to receive(:emit).with("Failed to collect final telemetry", instance_of(GithubRunner)).and_call_original

      nx.collect_final_telemetry
    end

    it "doesn't fail if it failed due to Net::SSH::AuthenticationFailed" do
      runner.update(conclusion: "success")
      expect(vm.sshable).to receive(:_cmd).and_raise Net::SSH::AuthenticationFailed.new("runneradmin")
      expect(Clog).to receive(:emit).with("Failed to collect final telemetry", instance_of(GithubRunner)).and_call_original

      nx.collect_final_telemetry
    end
  end

  describe "#destroy" do
    it "naps if runner not deregistered yet" do
      expect(client).to receive(:get).and_return(busy: false)
      expect(client).to receive(:delete)

      expect { nx.destroy }.to nap(5)
    end

    it "naps if runner still running a job" do
      runner.update(job_id: nil)
      expect(client).to receive(:get).and_return(busy: true)

      expect { nx.destroy }.to nap(15)
    end

    it "destroys resources and hops if runner deregistered" do
      vm.update(allocated_at: Time.now)
      expect(nx).to receive(:decr_destroy)
      expect(client).to receive(:get).and_raise(Octokit::NotFound.new({status: 404}))
      expect(client).not_to receive(:delete)
      expect(nx).to receive(:collect_final_telemetry)
      ps = Prog::Vnet::SubnetNexus.assemble(vm.project_id, allow_only_ssh: true).subject
      firewall = ps.firewalls.first
      Nic.create(private_subnet_id: ps.id, private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fbb::/79", name: "runner-nic", state: "active", vm_id: vm.id)
      expect(vm).to receive(:incr_destroy)

      expect { nx.destroy }.to hop("wait_vm_destroy")
      expect(ps.destroy_set?).to be(true)
      expect(firewall).not_to exist
      expect(nx.vm_family).to eq("standard")
      expect(nx.strand.stack[0]["vm_family"]).to eq("standard")
    end

    it "keeps the private subnet the installation shares between its runners" do
      runner.incr_skip_deregistration
      Strand.create_with_id(vm, prog: "Vm::Nexus", label: "wait")
      ps = Prog::Vnet::SubnetNexus.assemble(vm.project_id, allow_only_ssh: true).subject
      installation.add_private_subnet(ps)
      firewall = ps.firewalls.first
      Nic.create(private_subnet_id: ps.id, private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fbb::/79", name: "runner-nic", state: "active", vm_id: vm.id)

      expect { nx.destroy }.to hop("wait_vm_destroy")
      expect(ps.destroy_set?).to be(false)
      expect(firewall).to exist
      expect(vm.destroy_set?(cached: false)).to be(true)
    end

    it "keeps the GCP runner subnet all GCP runners share" do
      runner.incr_skip_deregistration
      Strand.create_with_id(vm, prog: "Vm::Nexus", label: "wait")
      Strand.create_with_id(gcp_runner_subnet, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
      Nic.create(private_subnet_id: gcp_runner_subnet.id, private_ipv4: "10.20.0.5/32", private_ipv6: "fd30:1:2:3::5/128", name: "runner-nic", state: "active", vm_id: vm.id)

      expect { nx.destroy }.to hop("wait_vm_destroy")
      expect(gcp_runner_subnet.destroy_set?).to be(false)
      expect(vm.destroy_set?(cached: false)).to be(true)
    end

    it "skip deregistration and destroy vm immediately" do
      vm.update(allocated_at: Time.now)
      expect(nx).to receive(:decr_destroy)
      expect(runner).to receive(:skip_deregistration_set?).and_return(true)
      expect(nx).to receive(:collect_final_telemetry)
      expect(vm).to receive(:incr_destroy)

      expect { nx.destroy }.to hop("wait_vm_destroy")
    end

    it "skips deregistration when workflow job status is completed" do
      runner.update(status: "completed")
      expect(client).not_to receive(:get)

      expect { nx.destroy }.to hop("wait_vm_destroy")
    end

    it "do not skip deregistration when workflow job status is not completed" do
      runner.update(status: "in_progress")
      expect(client).to receive(:get).and_return(busy: true)

      expect { nx.destroy }.to nap(15)
    end

    it "does not collect telemetry if the vm not allocated" do
      vm.update(vm_host_id: nil)
      expect(nx).to receive(:decr_destroy)
      expect(client).to receive(:get).and_raise(Octokit::NotFound.new({status: 404}))
      expect(nx).not_to receive(:collect_final_telemetry)
      expect(vm).to receive(:incr_destroy)

      expect { nx.destroy }.to hop("wait_vm_destroy")
    end

    it "does not destroy vm if it's already destroyed" do
      runner.update(vm_id: nil, location_id: nil)
      expect(nx).to receive(:vm).and_return(nil).at_least(:once)
      expect(nx).to receive(:decr_destroy)
      expect(client).to receive(:get).and_raise(Octokit::NotFound.new({status: 404}))
      expect(client).not_to receive(:delete)

      expect { nx.destroy }.to hop("wait_vm_destroy")
    end

    it "updates custom label allocated runner count" do
      custom_label = GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 5)
      expect(runner).to receive(:skip_deregistration_set?).and_return(true)
      expect(runner).to receive(:actual_label).and_return("custom-label-1").twice
      expect(runner).to receive(:installation_id).and_return(installation.id).twice

      expect { nx.destroy }.to hop("wait_vm_destroy")
      custom_label.reload
      expect(custom_label.allocated_runner_count).to eq(4)
    end

    it "does not decrement custom label allocated runner count when already zero" do
      custom_label = GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4", concurrent_runner_count_limit: 10, allocated_runner_count: 0)
      expect(runner).to receive(:skip_deregistration_set?).and_return(true)
      expect(runner).to receive(:actual_label).and_return("custom-label-1").exactly(3).times
      expect(runner).to receive(:installation_id).and_return(installation.id).exactly(3).times
      expect(Clog).to receive(:emit).with("failed to decrement custom label allocated runner count", instance_of(Hash)).and_call_original

      expect { nx.destroy }.to hop("wait_vm_destroy")
      custom_label.reload
      expect(custom_label.allocated_runner_count).to eq(0)
    end
  end

  describe "#wait_vm_destroy" do
    it "extends the deadline and naps if vm not destroyed yet" do
      refresh_frame(nx, new_values: {"deadline_target" => nil, "deadline_at" => (now + 60).to_s})
      expect { nx.wait_vm_destroy }.to nap(10)
      expect(Time.new(nx.frame["deadline_at"])).to eq(now + 15 * 60)
    end

    it "pops if vm destroyed" do
      expect(nx).to receive(:vm).and_return(nil)
      expect(runner).to receive(:destroy)

      expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
    end

    describe "recording the completed workflow job" do
      let(:workflow_run_create_date) { Date.new(2026, 2, 4) }

      let(:workflow_run) do
        repository = GithubRepository.create(installation_id: installation.id, name: "test-repo")
        GithubActiveWorkflowRun.create(installation_id: installation.id, repository_id: repository.id, create_date: workflow_run_create_date, repository_name: "test-repo", run_id: 456, run_attempt: 2, head_branch: "main", head_repository_full_name: "test-repo", event: "push", status: "in_progress", display_title: "CI", commit_message: "cm", actor_login: "al", cache_scope: "main")
      end

      before do
        GithubCompletedWorkflowJob.create_partition(workflow_run_create_date)
        runner.update(repository_id: workflow_run.repository_id, job_id: 789, run_id: 456, run_attempt: 2, head_branch: "main", workflow_name: "CI", job_name: "test", job_created_at: now + 5, job_started_at: now + 25, job_completed_at: now + 95, status: "completed", conclusion: "success", ready_at: now + 30, completed_at: now + 100.25, billed_vm_size: "standard-4")
        expect(nx).to receive(:vm).and_return(nil)
      end

      def completed_jobs
        GithubCompletedWorkflowJob.where(repository_id: workflow_run.repository_id)
      end

      it "inserts a completed workflow job before destroying the runner" do
        runner.update(actual_label: "custom-label")

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(runner).not_to exist
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(0)
        expect(completed_jobs.all.map(&:values)).to eq([{
          repository_id: workflow_run.repository_id,
          job_id: 789,
          workflow_run_create_date:,
          installation_id: installation.id,
          runner_id: runner.id,
          runner_vm_id: runner.vm_id,
          created_at: now,
          completed_at: now + 100.25,
          run_id: 456,
          run_attempt: 2,
          head_branch: "main",
          workflow_name: "CI",
          job_name: "test",
          job_created_at: now + 5,
          job_started_at: now + 25,
          job_completed_at: now + 95,
          ready_at: now + 30,
          status: "completed",
          conclusion: "success",
          label: "ubicloud-standard-4",
          actual_label: "custom-label",
          billed_vm_size: "standard-4",
          vm_family: "standard",
          duration: 71, # (completed_at - ready_at).ceil
        }])
      end

      it "stores the duration from the job start if the job started after the runner was ready" do
        runner.update(job_started_at: now + 40)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map(:duration)).to eq([61])
      end

      it "uses the runner label if there is no actual label" do
        runner.update(actual_label: nil)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map(:actual_label)).to eq(["ubicloud-standard-4"])
      end

      it "uses the vm family stored in the frame if present" do
        nx.vm_family = "premium"

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map(:vm_family)).to eq(["premium"])
      end

      it "uses the vm family from the billed vm size if the frame does not have a vm family" do
        runner.update(billed_vm_size: "premium-8-arm")

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map(:vm_family)).to eq(["premium"])
      end

      it "does not insert a completed workflow job if the runner job_id column is not set" do
        runner.update(job_id: nil)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
      end

      it "does not insert a completed workflow job if the runner was not registered" do
        runner.update(runner_id: nil)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
      end

      it "does not insert a completed workflow job if the runner did not complete" do
        runner.update(completed_at: nil)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
      end

      it "inserts a completed workflow job if the workflow run has already completed" do
        workflow_run.destroy
        GithubCompletedWorkflowRun.create_partition(workflow_run_create_date)
        GithubCompletedWorkflowRun.insert(repository_id: workflow_run.repository_id, run_id: 456, run_attempt: 2, create_date: workflow_run_create_date, installation_id: installation.id, created_at: now, run_started_at: now, completed_at: now, event: "push", status: "completed", conclusion: "success", display_title: "CI", actor_login: "al", duration: 90)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map([:job_id, :workflow_run_create_date])).to eq([[789, workflow_run_create_date]])
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(0)
      end

      it "uses the workflow run attempt start date from GitHub if there is no active or recently completed workflow run" do
        runner.update(run_attempt: 1)
        expect(client).to receive(:get).with("repos/test-repo/actions/runs/456/attempts/1").and_return({created_at: Time.utc(2026, 2, 3, 23, 30), run_started_at: Time.utc(2026, 2, 4, 0, 30)})

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.select_map([:job_id, :run_attempt, :workflow_run_create_date])).to eq([[789, 1, workflow_run_create_date]])
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(0)
      end

      it "logs and does not insert a completed workflow job if the workflow run attempt from GitHub has no run_started_at" do
        runner.update(run_attempt: 1)
        expect(client).to receive(:get).with("repos/test-repo/actions/runs/456/attempts/1").and_return({created_at: Time.utc(2026, 2, 3, 23, 30), run_started_at: nil})
        expect(Clog).to receive(:emit).with("no run_started_at for github workflow job, skipping completed workflow job insertion", {github_completed_workflow_job_skipped: {github_runner: runner}}).and_call_original
        allow(Clog).to receive(:emit).and_call_original

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(1)
      end

      it "logs and does not insert a completed workflow job if fetching the workflow run attempt from GitHub fails" do
        runner.update(run_attempt: 1)
        expect(client).to receive(:get).with("repos/test-repo/actions/runs/456/attempts/1").and_raise(Octokit::NotFound)
        expect(Clog).to receive(:emit).with("error contacting GitHub to get run_started_at for runner, skipping completed workflow job insertion", hash_including(github_completed_workflow_job_skipped: {github_runner: runner}, exception: hash_including(class: "Octokit::NotFound"))).and_call_original
        allow(Clog).to receive(:emit).and_call_original

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(1)
      end

      it "does not insert a completed workflow job if the runner run_id column is not set" do
        runner.update(run_id: nil)

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(completed_jobs.count).to eq(0)
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(1)
      end

      it "logs and still destroys the runner if inserting the completed workflow job fails" do
        workflow_run.update(create_date: Date.today + 3)
        expect(Clog).to receive(:emit).with("failed to insert completed github workflow job", instance_of(Hash)).and_call_original

        expect { nx.wait_vm_destroy }.to exit({"msg" => "github runner deleted"})
        expect(runner).not_to exist
        expect(completed_jobs.count).to eq(0)
        expect(DeletedRecord.where(model_name: "GithubRunner", record_id: runner.id).count).to eq(1)
      end
    end
  end

  describe ".busy?" do
    it "returns nil if runner_id is not set" do
      runner.runner_id = nil
      expect(nx.busy?).to be_nil
    end
  end
end

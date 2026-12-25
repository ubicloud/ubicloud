# frozen_string_literal: true

require_relative "spec_helper"
require "octokit"

RSpec.describe Project do
  subject(:project) { described_class.create(name: "test") }

  let(:gcp_runner_location) {
    Location.create(name: "gcp-europe-west3", provider: "gcp", display_name: "gcp-runners-europe-west3", ui_name: "gcp-runners-europe-west3", visible: false, project_id: described_class.create(name: "runner-service").id)
  }

  it "#visible_location_names returns feature flagged locations and locations of hosts owned by the project" do
    expect(project.visible_location_names).to eq []
    project.set_ff_visible_locations(["latitude-ai"])
    other_project_id = described_class.create(name: "other").id
    [["latitude-fra", project.id], ["latitude-ai", project.id], ["us-west-u1-ps", other_project_id], ["tr-ist-u1", nil]].each do |location_name, project_id|
      create_vm_host(location_id: Location[name: location_name].id, project_id:)
    end
    expect(project.visible_location_names).to contain_exactly("latitude-ai", "latitude-fra")
  end

  it "#project_id_match? should return whether the given project_id matches the project's id" do
    expect(project.project_id_match?(project.id)).to be true
    expect(project.project_id_match?(described_class.generate_uuid)).to be false
  end

  describe "#validate" do
    invalid_name = "must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number"

    it "validates that name for new object is not empty and has correct format" do
      project = described_class.new
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq(["is not present", invalid_name])

      project.name = "@"
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq([invalid_name])

      project.name = "a"
      expect(project.valid?).to be true

      project.name = "a-"
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq([invalid_name])

      project.name = "a-b"
      expect(project.valid?).to be true

      project.name = "a-#{"b" * 63}"
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq([invalid_name])
    end

    it "validates that name for existing object is valid if the name has changed" do
      expect(project.valid?).to be true

      project.name = "-"
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq([invalid_name])

      project.name = "a"
      expect(project.valid?).to be true

      project.name = "@"
      expect(project.valid?).to be false
      expect(project.errors[:name]).to eq([invalid_name])
    end
  end

  describe ".has_valid_payment_method?" do
    it "returns true when Stripe not enabled" do
      expect(Config).to receive(:stripe_secret_key).and_return(nil)
      expect(project.has_valid_payment_method?).to be true
    end

    it "returns true when discount is 100" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key")
      ResourceDiscount.create(project_id: project.id, discount_percent: 100, active_from: Time.utc(Time.now.year, Time.now.month), name: "Full discount")
      expect(project.has_valid_payment_method?).to be true
    end

    it "returns false when no billing info" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key")
      expect(project.has_valid_payment_method?).to be false
    end

    it "returns false when no payment method" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key")
      bi = BillingInfo.create(stripe_id: "cus")
      project.update(billing_info_id: bi.id)
      expect(project.has_valid_payment_method?).to be false
    end

    it "returns true when has valid payment method" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key")
      bi = BillingInfo.create(stripe_id: "cus123")
      PaymentMethod.create(billing_info_id: bi.id, stripe_id: "pm123")
      project.update(billing_info_id: bi.id)
      expect(project.has_valid_payment_method?).to be true
    end

    it "returns true when has some credits" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key")
      bi = BillingInfo.create(stripe_id: "cus")
      project.update(billing_info_id: bi.id)
      ResourceCredit.create(project_id: project.id, amount: 100, active_from: Time.utc(Time.now.year, Time.now.month), name: "Test credit")
      expect(project.has_valid_payment_method?).to be true
    end
  end

  describe ".soft_delete" do
    it "deletes github installations" do
      SubjectTag.create(project_id: project.id, name: "test").add_subject(project.id)
      AccessControlEntry.new_with_id(project_id: project.id, subject_id: project.id).save_changes(validate: false)
      github_installation = GithubInstallation.create(installation_id: 123, name: "test-install", project_id: project.id, type: "User")

      expect { project.soft_delete }
        .to change { Strand.where(prog: "Github::DestroyGithubInstallation", stack: Sequel.pg_jsonb([{"subject_id" => github_installation.id}])).count }.from(0).to(1)
        .and change(SubjectTag, :count).from(1).to(0)
        .and change(AccessControlEntry, :count).from(1).to(0)
        .and change { project.reload.visible }.from(true).to(false)
        .and change { GithubInstallation.with_github_installation_id(123) }.from(github_installation).to(nil)
    end
  end

  describe ".active?" do
    it "returns false if it's soft deleted" do
      project.update(visible: false)
      expect(project.active?).to be false
    end

    it "returns false if any accounts is suspended" do
      project = described_class.create(name: "test")
      Account.create(email: "user1@example.com").tap { it.add_project(project) }
      Account.create(email: "user2@example.com").tap { it.add_project(project) }.update(suspended_at: Time.now)
      expect(project.active?).to be false
    end

    it "returns true if any condition not match" do
      project = described_class.create(name: "test")
      Account.create(email: "user1@example.com").tap { it.add_project(project) }
      expect(project.active?).to be true
    end
  end

  describe ".default_location" do
    it "returns the location with the highest available core capacity" do
      [
        {allocation_state: "accepting", location_id: Location::HETZNER_FSN1_ID, total_cores: 10, used_cores: 3},
        {allocation_state: "accepting", location_id: Location::HETZNER_FSN1_ID, total_cores: 10, used_cores: 3},
        {allocation_state: "accepting", location_id: Location::HETZNER_FSN1_ID, total_cores: 10, used_cores: 1},
        {allocation_state: "accepting", location_id: Location::LEASEWEB_WDC02_ID, total_cores: 100, used_cores: 99},
        {allocation_state: "draining", location_id: Location::HETZNER_HEL1_ID, total_cores: 100, used_cores: 0},
        {allocation_state: "accepting", location_id: Location::GITHUB_RUNNERS_ID, total_cores: 100, used_cores: 0},
      ].each { create_vm_host(**it) }

      expect(project.default_location).to eq("github-runners")
    end

    it "ignores ember hosts, which take no VMs" do
      create_vm_host(allocation_state: "accepting", location_id: Location::HETZNER_FSN1_ID, total_cores: 10, used_cores: 3)
      create_vm_host(allocation_state: "accepting", location_id: Location::HETZNER_HEL1_ID, total_cores: 100, used_cores: 0, accepts_embers: true)

      expect(project.default_location).to eq("eu-central-h1")
    end

    it "provides first location when location with highest available core capacity cannot be determined" do
      expect(project.default_location).to eq "eu-central-h1"
    end
  end

  describe "#cutoff?" do
    it "returns false if cutoff_at is not set" do
      expect(project.cutoff?).to be false
    end

    it "returns false if cutoff_at is before the start of the current month" do
      now = Time.now.utc
      project.update(cutoff_at: Time.utc(now.year, now.month) - 1)
      expect(project.cutoff?).to be false
    end

    it "returns true if cutoff_at is in the current month" do
      project.update(cutoff_at: Time.now)
      expect(project.cutoff?).to be true
    end
  end

  describe "#current_invoice" do
    it "works even if most recent invoice end date is in the future" do
      project = described_class.create(name: "dummy-name")
      t = Time.now
      expect(project.current_invoice).to be_a Invoice
      Invoice.create(project_id: project.id, content: {}, begin_time: t, end_time: t + 86400, status: "current", invoice_number: "2")
      expect(project.current_invoice).to be_a Invoice
      Invoice.create(project_id: project.id, content: {}, begin_time: t, end_time: t - 86400, status: "current", invoice_number: "1", created_at: t - 1)
      expect(project.current_invoice).to be_a Invoice
    end
  end

  describe "#projected_invoice" do
    def create_vm_record(span)
      vm = create_vm(project_id: project.id)
      BillingRecord.create(
        project_id: project.id,
        resource_id: vm.id,
        resource_name: vm.name,
        span:,
        billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"],
        amount: vm.vcpus,
      )
    end

    it "projects an open vm record to the end of the month with the duration cap" do
      br = create_vm_record(Sequel::Postgres::PGRange.new(Time.utc(2026, 11), nil))

      invoice = project.projected_invoice(now: Time.utc(2026, 11, 15))

      expect(invoice.begin_time).to eq(Time.utc(2026, 11))
      expect(invoice.end_time).to eq(Time.utc(2026, 12))
      expect(invoice.subtotal).to eq((br.amount * 672 * 60 * br.billing_rate["unit_price"]).round(3))
    end

    it "projects into the next year when the current month is December" do
      invoice = project.projected_invoice(now: Time.utc(2026, 12, 15))

      expect(invoice.end_time).to eq(Time.utc(2027, 1))
    end
  end

  it "sets and gets feature flags" do
    mod = Module.new
    described_class.feature_flag(:dummy_flag1, :dummy_flag2, into: mod)
    project = described_class.create(name: "dummy-name", feature_flags: {"dummy_flag2" => "val2", "not_exists_flag" => "no"})
    project.extend(mod)

    expect(project.get_ff_dummy_flag1).to be_nil
    expect(project.get_ff_dummy_flag2).to eq("val2")
    expect(project.feature_flags).to have_key("not_exists_flag")
    project.set_ff_dummy_flag1("new-value")
    expect(project.get_ff_dummy_flag1).to eq("new-value")
    expect(project.get_ff_dummy_flag2).to eq("val2")
    expect(project.feature_flags).not_to have_key("not_exists_flag")
  end

  it "does not count vms in dedicated locations with hosts owned by the project against the vcpu quota" do
    dedicated_location_id = Location[name: "us-west-u1-dedicated"].id
    Prog::Vm::Nexus.assemble("a a", project.id, location_id: dedicated_location_id, size: "standard-4")
    create_vm_host(location_id: dedicated_location_id, project_id: described_class.create(name: "other").id)
    create_vm_host(location_id: dedicated_location_id)
    expect(project.dedicated_location_ids_dataset.select_map(:id)).to eq []
    expect(project.current_resource_usage("VmVCpu")).to eq 4

    create_vm_host(location_id: dedicated_location_id, project_id: project.id)
    expect(project.dedicated_location_ids_dataset.select_map(:id)).to eq [dedicated_location_id]
    expect(project.current_resource_usage("VmVCpu")).to eq 0

    Location.where(id: dedicated_location_id).update(dedicated: false)
    expect(project.dedicated_location_ids_dataset.select_map(:id)).to eq []
    expect(project.current_resource_usage("VmVCpu")).to eq 4
  end

  it "calculates current resource usage" do
    expect(project.current_resource_usage("VmVCpu")).to eq 0
    vm1 = nil
    expect {
      vm1 = Prog::Vm::Nexus.assemble("a a", project.id).subject
    }.to change { project.current_resource_usage("VmVCpu") }.from(0).to(2)
    expect {
      Prog::Vm::Nexus.assemble("a a", project.id, size: "standard-4")
    }.to change { project.current_resource_usage("VmVCpu") }.from(2).to(6)

    gi = GithubInstallation.create(installation_id: 1, name: "a", project_id: project.id, type: "a")
    gr = gi.add_runner(label: "ubicloud", repository_name: "a/a")
    gr.update(vm_id: vm1.id, location_id: vm1.location_id)
    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 0
    grst = Strand.new(id: gr.id, label: "start", prog: "Prog::Github::GithubRunnerNexus")
    expect { grst.update(label: "wait_vm") }.to change { project.current_resource_usage("GithubRunnerVCpu") }.from(0).to(2)
    gr2 = gi.add_runner(label: "ubicloud-standard-16-arm", repository_name: "a/a")
    vm2 = create_vm(project_id: project.id, name: "test-vm-2")
    gr2.update(vm_id: vm2.id, location_id: vm2.location_id)
    grst2 = Strand.new(id: gr2.id, label: "wait_concurrency_limit", prog: "Prog::Github::GithubRunnerNexus")
    expect { grst2.update(label: "wait_vm") }.to change { project.current_resource_usage("GithubRunnerVCpuArm") }.from(0).to(16)
    gr3 = gi.add_runner(label: "ubicloud-standard-60", repository_name: "a/a")
    vm3 = create_vm(project_id: project.id, name: "test-vm-3")
    gr3.update(vm_id: vm3.id, location_id: vm3.location_id)
    grst3 = Strand.new(id: gr3.id, label: "wait_concurrency_limit", prog: "Prog::Github::GithubRunnerNexus")
    expect { grst3.update(label: "wait_vm") }.to change { project.current_resource_usage("GithubRunnerVCpu") }.from(2).to(62)

    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
    expect {
      Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "a", target_vm_size: "standard-2", target_storage_size_gib: 64)
    }.to change { project.current_resource_usage("PostgresVCpu") }.from(0).to(2)
    expect {
      Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "b", target_vm_size: "standard-4", target_storage_size_gib: 128)
    }.to change { project.current_resource_usage("PostgresVCpu") }.from(2).to(6)

    expect(Config).to receive(:kubernetes_service_project_id).and_return(project.id).at_least(:once)
    expect(project.current_resource_usage("KubernetesVCpu")).to eq 0
    cluster = nil
    expect {
      cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "a", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, cp_node_count: 1).subject
    }.to change { project.current_resource_usage("KubernetesVCpu") }.from(0).to(2)
    expect {
      Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "a-np", node_count: 3, kubernetes_cluster_id: cluster.id, target_node_size: "standard-4").subject
    }.to change { project.current_resource_usage("KubernetesVCpu") }.from(2).to(14)

    expect(project.current_resource_usage("MachineImageVersion")).to eq 0
    mi = MachineImage.create(name: "img", arch: "x64", project_id: project.id, location_id: Location::HETZNER_FSN1_ID)
    expect {
      MachineImageVersion.create(machine_image_id: mi.id, version: "1.0", actual_size_mib: 100)
      MachineImageVersion.create(machine_image_id: mi.id, version: "1.1", actual_size_mib: 100)
    }.to change { project.current_resource_usage("MachineImageVersion") }.from(0).to(2)

    expect { project.current_resource_usage("UnknownResource") }.to raise_error(RuntimeError)
  end

  it "calculates github runner vcpu usage separately for metal and alien placements" do
    expect(Config).to receive(:github_runner_aws_location_id).and_return(Location::HETZNER_HEL1_ID).at_least(:once)
    expect(Config).to receive(:github_runner_gcp_location_id).and_return(gcp_runner_location.id).exactly(5).times
    gi = GithubInstallation.create(installation_id: 2, name: "b", project_id: project.id, type: "a")

    metal_vm = create_vm(location_id: Location::HETZNER_FSN1_ID, vcpus: 2, project_id: project.id)
    gr_metal = gi.add_runner(label: "ubicloud", repository_name: "a/a")
    gr_metal.update(vm_id: metal_vm.id, location_id: metal_vm.location_id)
    Strand.create(id: gr_metal.id, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 2
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 0

    alien_vm = create_vm(location_id: Location::HETZNER_HEL1_ID, vcpus: 4, project_id: project.id, name: "alien-vm")
    gr_alien = gi.add_runner(label: "ubicloud-standard-4", repository_name: "a/a")
    gr_alien.update(vm_id: alien_vm.id, location_id: alien_vm.location_id)
    Strand.create(id: gr_alien.id, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 2
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 4

    alien_arm_vm = create_vm(location_id: Location::HETZNER_HEL1_ID, vcpus: 16, project_id: project.id, name: "alien-arm-vm")
    gr_alien_arm = gi.add_runner(label: "ubicloud-standard-16-arm", repository_name: "a/a")
    gr_alien_arm.update(vm_id: alien_arm_vm.id, location_id: alien_arm_vm.location_id)
    Strand.create(id: gr_alien_arm.id, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpuArmAws")).to eq 16

    gcp_vm = create_vm(location_id: gcp_runner_location.id, family: "c4d-standard", vcpus: 4, project_id: project.id, name: "gcp-vm")
    gr_gcp = gi.add_runner(label: "ubicloud-standard-4", repository_name: "a/a")
    gr_gcp.update(vm_id: gcp_vm.id, location_id: gcp_vm.location_id)
    Strand.create_with_id(gr_gcp, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    gcp_arm_vm = create_vm(location_id: gcp_runner_location.id, family: "c4a-standard", arch: "arm64", vcpus: 4, project_id: project.id, name: "gcp-arm-vm")
    gr_gcp_arm = gi.add_runner(label: "ubicloud-standard-4-arm", repository_name: "a/a")
    gr_gcp_arm.update(vm_id: gcp_arm_vm.id, location_id: gcp_arm_vm.location_id)
    Strand.create_with_id(gr_gcp_arm, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 2
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 4
    expect(project.current_resource_usage("GithubRunnerVCpuArm")).to eq 0
    expect(project.current_resource_usage("GithubRunnerVCpuArmAws")).to eq 16

    gr_unplaced = gi.add_runner(label: "ubicloud-standard-8", repository_name: "a/a")
    Strand.create(id: gr_unplaced.id, label: "allocate_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 10
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 4
  end

  it "keeps gcp runners out of the metal vcpu usage when only the gcp alien location is configured" do
    expect(Config).to receive(:github_runner_gcp_location_id).and_return(gcp_runner_location.id)
    gi = GithubInstallation.create(installation_id: 4, name: "d", project_id: project.id, type: "a")

    metal_vm = create_vm(vcpus: 2, project_id: project.id)
    gr_metal = gi.add_runner(label: "ubicloud", repository_name: "a/a")
    gr_metal.update(vm_id: metal_vm.id, location_id: metal_vm.location_id)
    Strand.create_with_id(gr_metal, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    gcp_vm = create_vm(location_id: gcp_runner_location.id, family: "c4d-standard", vcpus: 4, project_id: project.id, name: "gcp-vm")
    gr_gcp = gi.add_runner(label: "ubicloud-standard-4", repository_name: "a/a")
    gr_gcp.update(vm_id: gcp_vm.id, location_id: gcp_vm.location_id)
    Strand.create_with_id(gr_gcp, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    gr_unplaced = gi.add_runner(label: "ubicloud-standard-8", repository_name: "a/a")
    Strand.create_with_id(gr_unplaced, label: "allocate_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 10
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 0
  end

  it "counts metal, aws, and gcp runners together when the project has a hard concurrency limit" do
    expect(Config).to receive(:github_runner_aws_location_id).at_least(:once).and_return(Location::HETZNER_HEL1_ID)
    expect(Config).to receive(:github_runner_gcp_location_id).at_least(:once).and_return(gcp_runner_location.id)
    gi = GithubInstallation.create(installation_id: 5, name: "e", project_id: project.id, type: "a")
    [
      ["ubicloud-standard-2", Location::HETZNER_FSN1_ID],
      ["ubicloud-standard-4", Location::HETZNER_HEL1_ID],
      ["ubicloud-standard-8", gcp_runner_location.id],
      ["ubicloud-standard-2-arm", Location::HETZNER_FSN1_ID],
      ["ubicloud-standard-16-arm", Location::HETZNER_HEL1_ID],
    ].each do |label, location_id|
      vm = create_vm(location_id:, project_id: project.id, name: "vm-#{label}")
      Prog::Github::GithubRunnerNexus.assemble(gi, repository_name: "a/a", label:).update(label: "wait").subject.update(vm_id: vm.id, location_id:)
    end

    expect { project.set_ff_hard_runner_concurrency_limit(true) }
      .to change { project.current_resource_usage("GithubRunnerVCpu") }.from(2).to(14)
      .and change { project.current_resource_usage("GithubRunnerVCpuArm") }.from(2).to(18)
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 4
    expect(project.current_resource_usage("GithubRunnerVCpuArmAws")).to eq 16
  end

  it "counts no alien vcpu usage when the aws alien location isn't configured" do
    gi = GithubInstallation.create(installation_id: 3, name: "c", project_id: project.id, type: "a")
    vm = create_vm(project_id: project.id, name: "no-alien-vm", vcpus: 2)
    gr = gi.add_runner(label: "ubicloud", repository_name: "a/a")
    gr.update(vm_id: vm.id, location_id: vm.location_id)
    Strand.create(id: gr.id, label: "wait_vm", prog: "Prog::Github::GithubRunnerNexus")

    expect(project.current_resource_usage("GithubRunnerVCpu")).to eq 2
    expect(project.current_resource_usage("GithubRunnerVCpuAws")).to eq 0
  end

  it "calculates effective quota value" do
    project = described_class.create(name: "test")
    project.add_quota(ProjectQuota.new(value: 1000).tap { it.quota_id = "14fa6820-bf63-41d2-b35e-4a4dcefd1b15" })
    expect(project.effective_quota_value("VmVCpu")).to eq 32
    expect(project.effective_quota_value("GithubRunnerVCpu")).to eq 1000
    expect(project.effective_quota_value("GithubRunnerVCpuArm")).to eq 100
    expect(project.effective_quota_value("GithubRunnerVCpuAws")).to eq 128
    expect(project.effective_quota_value("GithubRunnerVCpuArmAws")).to eq 128
    expect(project.effective_quota_value("PostgresVCpu")).to eq 128

    project.reputation = "verified"
    expect(project.effective_quota_value("VmVCpu")).to eq 256
    expect(project.effective_quota_value("GithubRunnerVCpu")).to eq 1000
    expect(project.effective_quota_value("GithubRunnerVCpuArm")).to eq 100
    expect(project.effective_quota_value("PostgresVCpu")).to eq 256

    project.reputation = "limited"
    project.quotas_dataset.destroy
    expect(project.effective_quota_value("VmVCpu")).to eq 16
    expect(project.effective_quota_value("GithubRunnerVCpu")).to eq 128
    expect(project.effective_quota_value("GithubRunnerVCpuArm")).to eq 50
    expect(project.effective_quota_value("GithubRunnerVCpuAws")).to eq 16
    expect(project.effective_quota_value("GithubRunnerVCpuArmAws")).to eq 16
    expect(project.effective_quota_value("PostgresVCpu")).to eq 16

    project.reputation = "verified"
    expect(project.effective_quota_value("GithubRunnerVCpuAws")).to eq 1000
    expect(project.effective_quota_value("GithubRunnerVCpuArmAws")).to eq 1000
  end

  it "verifies the project only if the payment is more than 5" do
    project.verify_by_payment(5)
    expect(project.reload.reputation).to eq "new"

    project.verify_by_payment(5.01)
    expect(project.reload.reputation).to eq "verified"
  end

  it "checks if quota is available" do
    Prog::Vm::Nexus.assemble("a a", project.id, size: "standard-4")
    Prog::Vm::Nexus.assemble("a a", project.id, size: "standard-4")
    Prog::Vm::Nexus.assemble("a a", project.id, size: "standard-2")
    project.add_quota(quota_id: ProjectQuota.default_quotas["VmVCpu"]["id"], value: 20)
    expect(project.quota_available?("VmVCpu", 5)).to be true
    expect(project.quota_available?("VmVCpu", 20)).to be false
  end

  it "#sole_admin? returns whether the given admin is the sole admin on the project" do
    st = SubjectTag.create(project_id: project.id, name: "Admin")
    account = Account.create(email: "test@example.com")
    expect(project.sole_admin?(account)).to be false

    project.add_account(account)
    expect(project.sole_admin?(account)).to be false

    st.add_member(account.id)
    expect(project.sole_admin?(account)).to be true

    account2 = Account.create(email: "test2@example.com")
    expect(project.sole_admin?(account)).to be true
    expect(project.sole_admin?(account2)).to be false

    project.add_account(account2)
    expect(project.sole_admin?(account)).to be true
    expect(project.sole_admin?(account2)).to be false

    st.add_member(account2.id)
    expect(project.sole_admin?(account)).to be false
    expect(project.sole_admin?(account2)).to be false

    st.remove_members([account.id])
    expect(project.sole_admin?(account)).to be false
    expect(project.sole_admin?(account2)).to be true

    mst = SubjectTag.create(project_id: project.id, name: "Member")
    st.add_member(mst.id)
    expect(project.sole_admin?(account)).to be false
    expect(project.sole_admin?(account2)).to be true
  end

  it "defaults gcp_dedicated_subnet_vpcs to false for new projects" do
    expect(project.gcp_dedicated_subnet_vpcs).to be false
  end

  describe ".service_project?" do
    it "is true for the id of any configured service project" do
      p = described_class.create(name: "svc")
      allow(Config).to receive(:kubernetes_service_project_id).and_return(p.id)
      expect(described_class.service_project?(p.id)).to be true
    end

    it "is false for a regular customer project" do
      p = described_class.create(name: "customer")
      expect(described_class.service_project?(p.id)).to be false
    end
  end
end

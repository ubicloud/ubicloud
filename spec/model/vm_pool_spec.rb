# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe VmPool do
  let(:pool) {
    described_class.create(
      size: 3,
      vm_size: "standard-2",
      boot_image: "img",
      location_id: Location::HETZNER_FSN1_ID,
      storage_size_gib: 86,
    )
  }

  describe ".pick_vm nil case" do
    it "returns nil if there are no vms" do
      expect(pool.pick_vm).to be_nil
    end

    it "returns nil if there are no vms in running state" do
      create_vm(pool_id: pool.id, display_state: "creating")
      expect(pool.pick_vm).to be_nil
    end
  end

  describe ".pick_vm" do
    it "returns the vm if there is one in running state" do
      vm = create_vm(pool_id: pool.id, display_state: "running")
      expect(pool.pick_vm).to eq(vm)
    end

    it "skips vms that a runner already uses" do
      installation = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: Project.create(name: "test-project").id)
      used_vm = create_vm(pool_id: pool.id, display_state: "running", name: "used-vm")
      runner = GithubRunner.create(installation_id: installation.id, repository_name: "test-repo", label: "ubicloud", vm_id: used_vm.id, location_id: used_vm.location_id)
      GithubRunner.create(installation_id: installation.id, repository_name: "test-repo", label: "ubicloud")
      expect(pool.pick_vm).to be_nil

      free_vm = create_vm(pool_id: pool.id, display_state: "running", name: "free-vm")
      expect(pool.pick_vm).to eq(free_vm)

      runner.update(vm_id: free_vm.id, location_id: free_vm.location_id)
      expect(pool.pick_vm).to eq(used_vm)
    end
  end
end

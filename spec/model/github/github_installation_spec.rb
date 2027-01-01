# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe GithubInstallation do
  subject(:installation) {
    described_class.create(installation_id: 123, project_id: Project.create(name: "default").id, name: "test-user", type: "User")
  }

  describe ".with_github_installation_id" do
    it "returns the installation with the given GitHub installation id" do
      installation
      expect(described_class.with_github_installation_id(123)).to eq(installation)
      expect(described_class.with_github_installation_id(456)).to be_nil
    end

    it "does not return the installation if it is being destroyed" do
      installation.this.update(created_at: described_class::CREATED_AT_CUTOFF)
      expect(described_class.with_github_installation_id(123)).to be_nil
    end
  end

  it "returns sum of used vm cores" do
    vms = [2, 4, 8].map { create_vm(cores: it) }

    # let's not create runner for the last vm
    vms[..1].each do |vm|
      gr = GithubRunner.create(installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id, repository_name: "test-repo", label: "ubicloud-standard-#{vm.cores}")
      Strand.create_with_id(gr, prog: "Github::RunnerNexus", label: "allocate_vm")
    end

    expect(installation.total_active_runner_vcpus).to eq(6)
  end

  it "returns sum of used vm cores for arm64" do
    vms = [2, 4].map { create_vm(cores: it, arch: "arm64") }

    vms.each do |vm|
      gr = GithubRunner.create(installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id, repository_name: "test-repo", label: "ubicloud-standard-#{vm.cores}-arm")
      Strand.create_with_id(gr, prog: "Github::RunnerNexus", label: "allocate_vm")
    end

    expect(installation.total_active_runner_vcpus).to eq(6)
  end

  describe "#family_filter" do
    it "returns the installation's family filter" do
      installation.update(allocator_preferences: {"family_filter" => ["premium"]})
      expect(installation.family_filter).to eq(["premium"])
    end

    it "returns standard if the installation has no family filter" do
      installation.update(allocator_preferences: {})
      expect(installation.family_filter).to eq(["standard"])
    end
  end

  describe "#cache_storage_gib" do
    it "returns effective quota if the premium is not enabled" do
      installation.update(allocator_preferences: {})
      expect(installation.cache_storage_gib).to eq(30)
    end

    it "returns 100GB if the premium is enabled" do
      expect(installation.cache_storage_gib).to eq(100)
    end

    it "returns effective quota if it is larger than premium" do
      installation.project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerCacheStorage"]["id"], value: 300)
      expect(installation.cache_storage_gib).to eq(300)
    end
  end
end

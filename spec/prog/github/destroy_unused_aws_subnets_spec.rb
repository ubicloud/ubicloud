# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Github::DestroyUnusedAwsSubnets do
  subject(:prog) { described_class.new(Strand.new(prog: "Github::DestroyUnusedAwsSubnets")) }

  let(:project) { Project.create(name: "test") }
  let(:location) { Location.create(name: "us-east-1", provider: "aws", project_id: project.id, display_name: "aws-us-east-1", ui_name: "AWS Virginia", visible: true) }
  let(:installation) { GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id) }
  let(:subnet) { add_subnet(installation, location.id) }

  before do
    allow(Config).to receive(:github_runner_aws_location_id).and_return(location.id)
    GithubCompletedWorkflowJob.create_partition(Date.new(2026, 1, 15))
  end

  def add_subnet(installation, location_id)
    ps = PrivateSubnet.create(name: "subnet-#{installation.installation_id}", location_id:, net4: "10.0.0.0/17", net6: "fd10::/64", project_id: project.id)
    Strand.create_with_id(ps, prog: "Vnet::SubnetNexus", label: "wait")
    installation.add_private_subnet(ps)
    ps
  end

  def add_job(vm_family:, completed_at: Time.now)
    GithubCompletedWorkflowJob.insert(
      repository_id: GithubRepository.generate_uuid,
      job_id: GithubCompletedWorkflowJob.count + 1,
      workflow_run_create_date: Date.new(2026, 1, 15),
      installation_id: installation.id,
      runner_id: GithubRunner.generate_uuid,
      runner_vm_id: Vm.generate_uuid,
      completed_at:,
      run_id: 111,
      run_attempt: 1,
      job_name: "test",
      job_created_at: completed_at - 60,
      job_started_at: completed_at - 50,
      ready_at: completed_at - 55,
      status: "completed",
      label: "ubicloud",
      actual_label: "ubicloud",
      billed_vm_size: "standard-2",
      vm_family:,
      duration: 50,
    )
  end

  def destroy_set?(ps)
    !Semaphore.where(strand_id: ps.id, name: "destroy").empty?
  end

  describe "#wait" do
    it "destroys the subnet and its firewall if the installation has no AWS job for 5 days" do
      firewall = Firewall.create(name: "subnet-default", location_id: location.id, project_id: project.id)
      firewall.associate_with_private_subnet(subnet, apply_firewalls: false)
      add_job(vm_family: "m8a", completed_at: Time.now - 6 * 24 * 60 * 60)
      add_job(vm_family: "standard")

      expect(Clog).to receive(:emit).with("destroying unused github aws subnet", {destroying_unused_github_aws_subnet: {private_subnet: subnet}}).and_call_original
      expect { prog.wait }.to nap(24 * 60 * 60)
      expect(destroy_set?(subnet)).to be true
      expect(firewall).not_to exist
    end

    it "keeps the subnet if the installation has a recent AWS job" do
      subnet
      add_job(vm_family: "m9g", completed_at: Time.now - 4 * 24 * 60 * 60)

      expect { prog.wait }.to nap(24 * 60 * 60)
      expect(destroy_set?(subnet)).to be false
    end

    it "keeps the subnet if a VM still uses it" do
      vm = create_vm(location_id: location.id, project_id: project.id)
      Nic.create(private_ipv6: "fd10::/128", private_ipv4: "10.0.0.12/32", mac: "00:11:22:33:44:55", encryption_key: "0x30", private_subnet_id: subnet.id, name: "nic", state: "active", vm_id: vm.id)

      expect { prog.wait }.to nap(24 * 60 * 60)
      expect(destroy_set?(subnet)).to be false
    end

    it "skips subnets that are already being destroyed" do
      subnet.incr_destroying

      expect { prog.wait }.to nap(24 * 60 * 60)
      expect(destroy_set?(subnet)).to be false
    end

    it "skips subnets in other locations" do
      other = GithubInstallation.create(name: "other", type: "Organization", installation_id: 456, project_id: project.id)
      ps = add_subnet(other, Location::HETZNER_FSN1_ID)

      expect { prog.wait }.to nap(24 * 60 * 60)
      expect(destroy_set?(ps)).to be false
    end
  end
end

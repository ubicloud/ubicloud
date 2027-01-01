# frozen_string_literal: true

class Prog::Github::DestroyUnusedAwsSubnets < Prog::Base
  UNUSED_PERIOD = 5 * 24 * 60 * 60

  label def wait
    unused_subnets.each do |private_subnet|
      Clog.emit("destroying unused github aws subnet", {destroying_unused_github_aws_subnet: {private_subnet:}})
      private_subnet.firewalls_dataset.destroy
      private_subnet.incr_destroy
    end

    nap 24 * 60 * 60
  end

  def unused_subnets
    installation_subnet = Sequel[:github_installation_private_subnet]
    cutoff = Time.now - UNUSED_PERIOD
    recent_aws_jobs = GithubCompletedWorkflowJob
      .where(installation_id: installation_subnet[:github_installation_id], vm_family: Option::AWS_FAMILY_OPTIONS)
      .where { completed_at > cutoff }

    unused_subnet_ids = DB[:github_installation_private_subnet]
      .where(location_id: Config.github_runner_aws_location_id)
      .exclude(recent_aws_jobs.exists)
      .select(:private_subnet_id)

    PrivateSubnet
      .where(id: unused_subnet_ids)
      .exclude(id: Nic.exclude(vm_id: nil).select(:private_subnet_id))
      .exclude(id: Semaphore.where(name: %w[destroy destroying]).select(:strand_id))
      .all
  end
end

# frozen_string_literal: true

class Prog::Postgres::PostgresResourcePoolNexus < Prog::Base
  subject_is :postgres_resource_pool

  # Each pooled resource creates its own VPC and elastic IP, so a large pool
  # that fills at once can reach EC2 rate and account limits.
  MAX_PROVISIONING = 3

  def self.assemble(project_id:, location_id:, vm_size:, version:, size:, hostname_version: Config.postgres_hostname_version_default)
    unless (project = Project[project_id])
      fail "No existing project"
    end

    unless (location = Location[location_id])
      fail "No existing location"
    end

    size_option = Option::POSTGRES_SIZE_OPTIONS[vm_size]
    unless size_option && location.aws? &&
        PostgresResource.available_families_and_sizes(location, project).include?([size_option.family, vm_size])
      fail Validation::ValidationFailed.new({vm_size: "Size is not available for PostgreSQL pools in this location"})
    end

    Validation.validate_postgres_version(version)

    DB.transaction do
      postgres_resource_pool = PostgresResourcePool.create(project_id: project.id, location_id: location.id, vm_size:, version:, hostname_version:, size:)
      Strand.create_with_id(postgres_resource_pool, prog: "Postgres::PostgresResourcePoolNexus", label: "wait")
    end
  end

  label def wait
    nap 60 unless postgres_resource_pool.project.get_ff_postgres_warm_pool

    resources = postgres_resource_pool.live_resources_dataset.all
    ready_ids = postgres_resource_pool.ready_resources_dataset.select_map(:id)
    excess = resources.size - postgres_resource_pool.size

    if excess > 0
      victims = resources.sort_by { [ready_ids.include?(it.id) ? 1 : 0, it.created_at] }.first(excess)
      destroy_resources(victims.map(&:id))
    elsif excess < 0
      size_option = postgres_resource_pool.size_option
      project = postgres_resource_pool.project
      if resources.size - ready_ids.size < MAX_PROVISIONING && !project.cutoff? && project.quota_available?("PostgresVCpu", size_option.vcpu_count)
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: postgres_resource_pool.project_id,
          location_id: postgres_resource_pool.location_id,
          name: "pool-#{SecureRandom.hex(8)}",
          target_vm_size: postgres_resource_pool.vm_size,
          target_storage_size_gib: PostgresResource.storage_sizes(postgres_resource_pool.location, size_option.family, size_option.vcpu_count).first,
          target_version: postgres_resource_pool.version,
          hostname_version: postgres_resource_pool.hostname_version,
          with_firewall_rules: false,
          pool_id: postgres_resource_pool.id,
        )
        nap 5
      end
    elsif ready_ids.size == resources.size && (mismatch = resources.find { !matches_pool?(it) })
      # One at a time and only when all others are ready, so most of the pool
      # stays claimable during an AMI rollout.
      destroy_resources([mismatch.id])
      nap 5
    end

    nap 60
  end

  label def destroy
    decr_destroy
    destroy_resources(postgres_resource_pool.live_resources_dataset.select_map(:id))
    hop_wait_resources_destroy
  end

  label def wait_resources_destroy
    nap 10 unless postgres_resource_pool.postgres_resources_dataset.empty?

    postgres_resource_pool.destroy
    pop "postgres pool destroyed"
  end

  # Locking makes a concurrent claim either finish first, which removes the
  # resource from the pool, or skip the resource.
  def destroy_resources(ids)
    Semaphore.incr(postgres_resource_pool.postgres_resources_dataset.where(id: ids).for_no_key_update.select_map(:id), "destroy")
  end

  def matches_pool?(postgres_resource)
    vm = postgres_resource.representative_server.vm
    postgres_resource.target_vm_size == postgres_resource_pool.vm_size &&
      postgres_resource.target_version == postgres_resource_pool.version &&
      postgres_resource.user_config.empty? &&
      postgres_resource.customer_firewall &&
      vm.boot_image == postgres_resource.boot_image(postgres_resource_pool.version, vm.arch, Config.postgres_default_image_family)
  end
end

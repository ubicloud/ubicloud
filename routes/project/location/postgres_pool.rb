# frozen_string_literal: true

class Clover
  hash_branch(:project_location_prefix, "postgres-pool") do |r|
    next unless @project.get_ff_postgres_warm_pool

    r.is api? do
      r.get do
        authorize("PostgresPool:view", @project)
        paginated_result(@project.postgres_resource_pools_dataset.where(location_id: @location.id).eager(:location, :live_resources, :ready_resources), Serializers::PostgresPool)
      end

      r.post do
        authorize("PostgresPool:create", @project)
        postgres_pool_post
      end
    end

    r.on :ubid_uuid do |id|
      pool = @project.postgres_resource_pools_dataset.first(id:, location_id: @location.id)
      check_found_object(pool)

      r.get api? do
        authorize("PostgresPool:view", pool)
        Serializers::PostgresPool.serialize(pool)
      end

      r.patch true do
        authorize("PostgresPool:edit", pool)
        handle_validation_failure("postgres-pool/index")
        check_cutoff
        size = typecast_params.Integer!("size")
        additional = size - pool.live_resources.size
        Validation.validate_vcpu_quota(@project, "PostgresVCpu", additional * pool.size_option.vcpu_count, name: :size) if additional > 0

        DB.transaction do
          pool.update(size:)
          pool.schedule_strand
          audit_log(pool, "update")
        end

        if api?
          Serializers::PostgresPool.serialize(pool)
        else
          flash["notice"] = "PostgreSQL pool size updated"
          r.redirect @project, "/postgres-pool"
        end
      end

      r.delete true do
        authorize("PostgresPool:delete", pool)
        DB.transaction do
          pool.incr_destroy
          audit_log(pool, "destroy")
        end

        if api?
          204
        else
          flash["notice"] = "PostgreSQL pool is being deleted"
          r.redirect @project, "/postgres-pool"
        end
      end
    end
  end
end

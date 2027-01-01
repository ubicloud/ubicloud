# frozen_string_literal: true

class Clover
  hash_branch(:project_prefix, "postgres-pool") do |r|
    next unless @project.get_ff_postgres_warm_pool

    r.get true do
      if api?
        paginated_result(dataset_authorize(@project.postgres_resource_pools_dataset, "PostgresPool:view").eager(:location, :live_resources, :ready_resources), Serializers::PostgresPool)
      else
        view "postgres-pool/index"
      end
    end

    r.web do
      r.get "create" do
        authorize("PostgresPool:create", @project)
        view "postgres-pool/create"
      end

      r.post true do
        handle_validation_failure("postgres-pool/create")
        authorize("PostgresPool:create", @project)
        @location = Location.for_project(@project.id).with_pk(typecast_params.ubid_uuid("location"))
        handle_invalid_location unless @location
        postgres_pool_post
      end
    end
  end
end

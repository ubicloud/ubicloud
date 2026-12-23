# frozen_string_literal: true

class Clover
  def postgres_post(name)
    authorize("Postgres:create", @project)
    fail Validation::ValidationFailed.new({billing_info: "Project doesn't have valid billing information"}) unless @project.has_valid_payment_method?
    check_cutoff

    size = typecast_params.nonempty_str!("size").gsub("burstable", "hobby")
    storage_size = typecast_params.pos_int("storage_size")
    ha_type = typecast_params.nonempty_str("ha_type", PostgresResource.ha_type_none)
    version = typecast_params.nonempty_str("version", PostgresResource.default_version)
    user_config = typecast_params.Hash("pg_config", {})
    pgbouncer_user_config = typecast_params.Hash("pgbouncer_config", {})
    tags = typecast_params.array(:Hash, "tags", [])
    with_firewall_rules = !typecast_params.bool("restrict_by_default")
    private_subnet_name = typecast_params.nonempty_str("private_subnet_name") if api?
    init_script = typecast_params.nonempty_str("init_script")

    postgres_params = {
      "location" => @location,
      "family" => Option::POSTGRES_SIZE_OPTIONS[size]&.family,
      "size" => size,
      "storage_size" => storage_size,
      "ha_type" => ha_type,
      "version" => version,
    }

    validate_postgres_input(name, postgres_params)
    private_subnet_ipv4_range = postgres_private_subnet_ipv4_range(@location)

    parsed_size = Option::POSTGRES_SIZE_OPTIONS[postgres_params["size"]]
    requested_standby_count = Option::POSTGRES_HA_OPTIONS[postgres_params["ha_type"]].standby_count

    validate_postgres_config(version, user_config, pgbouncer_user_config, memory_gib: parsed_size.memory_gib)

    args = {
      name:,
      target_vm_size: parsed_size.name,
      target_storage_size_gib: storage_size,
      target_version: version,
      ha_type:,
      with_firewall_rules:,
      private_subnet_name:,
      private_subnet_ipv4_range:,
      user_config:,
      pgbouncer_user_config:,
      tags:,
      init_script:,
    }

    pg = nil
    DB.transaction do
      pg = Prog::Postgres::PostgresResourceNexus.claim_from_pool(project: @project, location: @location, **args)&.subject
      # A claimed primary is already in the usage.
      requested_postgres_vcpu_count = (requested_standby_count + (pg ? 0 : 1)) * parsed_size.vcpu_count
      Validation.validate_vcpu_quota(@project, "PostgresVCpu", requested_postgres_vcpu_count)
      pg ||= Prog::Postgres::PostgresResourceNexus.assemble(project_id: @project.id, location_id: @location.id, **args).subject
      audit_log(pg, "create")
    end

    if api?
      Serializers::Postgres.serialize(pg, {detailed: true})
    else
      flash["notice"] = "'#{name}' will be ready in a few minutes"
      request.redirect pg, "/overview"
    end
  end

  def postgres_pool_post
    fail Validation::ValidationFailed.new({billing_info: "Project doesn't have valid billing information"}) unless @project.has_valid_payment_method?
    check_cutoff

    size = typecast_params.Integer!("size")
    vm_size = typecast_params.nonempty_str!("vm_size")
    version = typecast_params.nonempty_str("version", PostgresResource.default_version)

    pool = nil
    DB.transaction do
      pool = Prog::Postgres::PostgresResourcePoolNexus.assemble(project_id: @project.id, location_id: @location.id, vm_size:, version:, size:).subject
      Validation.validate_vcpu_quota(@project, "PostgresVCpu", size * pool.size_option.vcpu_count, name: :size)
      audit_log(pool, "create")
    end

    if api?
      Serializers::PostgresPool.serialize(pool)
    else
      flash["notice"] = "PostgreSQL pool created"
      request.redirect @project, "/postgres-pool"
    end
  end

  def postgres_private_subnet_ipv4_range(location)
    if (range = typecast_params.nonempty_str("private_subnet_ipv4_range"))
      Validation.validate_private_subnet_ipv4_range(range, project: @project, location:, key: "private_subnet_ipv4_range")
    end
  end

  POSTGRES_ACTION_LOG_MESSAGES = {
    postgres_scale: "Postgres database scale requested",
    postgres_ha_change: "Postgres database high availability change requested",
    postgres_upgrade: "Postgres database upgrade requested",
  }.freeze

  def postgres_action_log(pg, event, **details)
    Clog.emit(POSTGRES_ACTION_LOG_MESSAGES.fetch(event), {event => {
      resource_ubid: pg.ubid,
      project_ubid: @project.ubid,
      account_ubid: current_account.ubid,
      location: @location.display_name,
    }.merge(details)})
  end

  def postgres_list(tags_param: nil)
    dataset = dataset_authorize(@project.postgres_resources_dataset.eager(:project, :timeline, representative_server: [:semaphores, :strand, vm: :vm_storage_volumes]), "Postgres:view").eager(:semaphores, :location, strand: :children)

    if tags_param
      tags_param = tags_param.split(",")
      tags_param = tags_param.map! { |tag| tag.split(":", 2).map(&:strip) }
      tags_param = tags_param.map! { |key, value| {key:, value:} }
      tags_param.each do |tag|
        unless tag[:value]
          fail Validation::ValidationFailed.new({tags: "Invalid tag format. Expected format: key:value"})
        end
      end
      dataset = dataset.where(Sequel.pg_jsonb_op(:tags).contains(tags_param))
    end

    if api?
      dataset = dataset.where(location_id: @location.id) if @location
      paginated_result(dataset, Serializers::Postgres)
    else
      if (pool_id = typecast_params.ubid_uuid("pool"))
        dataset = dataset.where(pool_id:)
      end
      @postgres_databases = dataset.order(:name).all
        .group_by { |r| r.read_replica? ? r[:parent_id] : r[:id] }
        .flat_map { |group_id, rs| rs.sort_by { |r| r[:created_at] } }
      view "postgres/index"
    end
  end

  # Middle step of the resize and upgrade timelines. It names the maintenance
  # window if there is one, and offers to set one if there is not. subject is
  # what waits for the window, such as "Failover" or "The upgrade".
  def maintenance_window_step(pg, subject)
    if (window = pg.maintenance_window_label)
      ["hero-cog-8-tooth", "Wait for the maintenance window", h(window)]
    else
      link = "<a href=\"#{path(pg)}/settings\">Set a maintenance window</a>"
      ["hero-cog-8-tooth", "No maintenance window", "#{subject} starts right away. #{link}."]
    end
  end

  def postgres_option_metadata(option_tree)
    valid = OptionTreeGenerator.collect_valid_values(option_tree)
    {
      location: (valid["location"] || []).to_h { |l| [l.name, {display_name: l.display_name, ui_name: l.ui_name, provider: l.provider}] },
      family: Option::POSTGRES_FAMILY_OPTIONS.slice(*valid["family"]).transform_values { |v| {display_name: v.description, category: v.category} },
      size: Option::POSTGRES_SIZE_OPTIONS.slice(*valid["size"]).transform_values { |v| {vcpu: v.vcpu_count, memory_gib: v.memory_gib} },
      ha_type: Option::POSTGRES_HA_OPTIONS.slice(*valid["ha_type"]).transform_values { |v| {display_name: v.description, standby_count: v.standby_count} },
    }
  end

  def postgres_require_customer_firewall!
    unless (fw = @pg.customer_firewall)
      raise CloverError.new(400, "InvalidRequest", "PostgreSQL firewall was deleted, manage firewall rules using an appropriate firewall on the #{@pg.private_subnet.name} private subnet (id: #{@pg.private_subnet.ubid})")
    end

    fw
  end

  def validate_postgres_config(version, user_config, pgbouncer_user_config, memory_gib:)
    pg_validator = Validation::PostgresConfigValidator.new(version)
    pg_errors = pg_validator.validation_errors(user_config)

    pgbouncer_validator = Validation::PostgresConfigValidator.new("pgbouncer")
    pgbouncer_errors = pgbouncer_validator.validation_errors(pgbouncer_user_config)

    # Ceiling depends on how much memory the server has.
    shmem_percent_key = "ubicloud.shared_memory_percent"
    if (requested = user_config[shmem_percent_key]) && !pg_errors.key?(shmem_percent_key)
      max = Validation.postgres_max_shared_memory_percent(memory_gib)
      pg_errors[shmem_percent_key] = "must be at most #{max} on a server with #{memory_gib} GiB of memory" if Integer(requested, 10) > max
    end

    if pg_errors.any? || pgbouncer_errors.any?
      pg_errors = pg_errors.transform_keys { |key| "pg_config.#{key}" }
      pgbouncer_errors = pgbouncer_errors.transform_keys { |key| "pgbouncer_config.#{key}" }
      raise Validation::ValidationFailed.new(pg_errors.merge(pgbouncer_errors))
    end
  end

  def validate_postgres_input(name, postgres_params)
    Validation.validate_name(name)

    option_tree, option_parents = PostgresResource.generate_postgres_options(@project)

    begin
      Validation.validate_from_option_tree(option_tree, option_parents, postgres_params)
    rescue Validation::ValidationFailed => e
      fail Validation::ValidationFailed.new({size: "Invalid size."}) if e.details.key?(:family)

      raise e
    end

    Validation.validate_postgres_version(postgres_params["version"])
  end
end

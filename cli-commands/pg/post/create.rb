# frozen_string_literal: true

class UbiCli
  on("pg").run_on("create") do
    desc "Create a PostgreSQL database"

    options("ubi pg location/pg-name create [options]", key: :pg_create) do
      on("-f", "--flavor=type", "flavor (deprecated and ignored)")
      on("-h", "--ha-type=type", Option::POSTGRES_HA_OPTIONS.keys, "replication type")
      on("-s", "--size=size", Option::POSTGRES_LEGACY_SIZE_OPTIONS.keys, "server size")
      on("-S", "--storage-size=size", Option::POSTGRES_STORAGE_SIZE_OPTIONS.map(&:to_s), "storage size GB")
      on("-v", "--version=version", Option::POSTGRES_VERSION_OPTIONS, "PostgreSQL version")
      on("-c", "--pg-config=config", "postgres config (e.g. key1=value1,key2=value2)")
      on("-u", "--pgbouncer-config=config", "pgbouncer config (e.g. key1=value1,key2=value2)")
      on("-t", "--tags=tags", "tags (e.g. key1=value1,key2=value2)")
      on("-R", "--restrict-by-default", "restrict access by default (add firewall rules to allow access)")
      on("-P", "--private-subnet-name=name", "override name of created private subnet")
      on("-i", "--ipv4-range=cidr", "private IPv4 range of the created private subnet (e.g. 10.20.0.0/20)")
    end
    help_option_values("Replication Type:", Option::POSTGRES_HA_OPTIONS.keys)
    help_option_values("Size:", Option::POSTGRES_SIZE_OPTIONS.keys)
    help_option_values("Storage Size:", Option::POSTGRES_STORAGE_SIZE_OPTIONS)
    help_option_values("Version:", Option::POSTGRES_VERSION_OPTIONS)

    run do |opts, cmd|
      params = underscore_keys(opts[:pg_create]).transform_keys!(version: :target_version)
      params[:private_subnet_ipv4_range] = params.delete(:ipv4_range) if params[:ipv4_range]
      params.delete(:flavor)
      pg_tags_to_hash(params, cmd)
      params_to_hash(params, :pg_config, "config", cmd)
      params_to_hash(params, :pgbouncer_config, "pgbouncer config", cmd)
      id = sdk.postgres.create(location: @location, name: @name, **params).id
      response("PostgreSQL database created with id: #{id}")
    end
  end
end

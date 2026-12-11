# frozen_string_literal: true

module Ubicloud
  class Postgres < Model
    set_prefix "pg"

    set_fragment "postgres"

    set_columns :id, :name, :state, :location, :vm_size, :storage_size_gib, :version, :target_version, :ha_type, :flavor, :ca_certificates, :connection_string, :private_connection_string, :primary, :firewall_rules, :metric_destinations, :log_destinations, :tags, :maintenance_window_start_at, :backup_period_hours, :backup_window_start_at, :backup_retention_days, :latest_backup_started_at, :next_backup_at, :read_replica, :parent, :read_replicas

    def self._convert_tags_in_params_from_hash_to_array(params)
      if params[:tags]
        params[:tags] = params[:tags].map { |key, value| {key:, value:} }
      end
    end

    set_create_param_defaults do |params|
      params[:size] ||= "standard-2"
      Postgres._convert_tags_in_params_from_hash_to_array(params)
    end

    alias_method :_tags, :tags
    private :_tags
    # Return tags as a single hash instead of array of hashes with key and value keys.
    def tags
      _tags.to_h { it.values_at(:key, :value) }
    end

    # Schedule a restart of the PostgreSQL server. Returns self.
    def restart
      merge_into_values(adapter.post(_path("/restart")))
    end

    # Allow the given cidr (ip address range) access to the PostgreSQL database port (5432)
    # for this database. Returns a hash for the firewall rule.
    def add_firewall_rule(cidr, description: nil)
      rule = adapter.post(_path("/firewall-rule"), cidr:, description:)

      self[:firewall_rules]&.<<(rule)

      rule
    end

    # Delete the firewall rule with the given id.  Returns nil.
    def delete_firewall_rule(rule_id)
      check_no_slash(rule_id, "invalid rule id format")
      adapter.delete(_path("/firewall-rule/#{rule_id}"))

      self[:firewall_rules]&.delete_if { it[:id] == rule_id }

      nil
    end

    # Modify the firewall rule with the given id.  Returns the updated rule.
    def modify_firewall_rule(rule_id, cidr: nil, description: nil)
      check_no_slash(rule_id, "invalid rule id format")
      rule = adapter.patch(_path("/firewall-rule/#{rule_id}"), cidr:, description:)

      self[:firewall_rules]&.each { it.replace(rule) if it[:id] == rule_id }

      rule
    end

    # Add a metric destination for this database with the given URL. Authenticate with
    # basic auth by passing username and password, and/or with options:
    # {"authorization" => {"credentials" => token}} and {"headers" => {...}}.
    # Returns a hash for the metric destination.
    def add_metric_destination(url:, username: nil, password: nil, options: nil)
      md = adapter.post(_path("/metric-destination"), url:, username:, password:, options:)

      self[:metric_destinations]&.<<(md)

      md
    end

    # Add a metric destination for this database authenticating with a bearer token.
    # Pass headers for providers that also require custom headers (e.g. X-Scope-OrgID
    # for Mimir). Returns a hash for the metric destination.
    def add_bearer_metric_destination(url:, token:, headers: {})
      options = {"authorization" => {"type" => "Bearer", "credentials" => token}}
      options["headers"] = headers unless headers.empty?
      add_metric_destination(url:, options:)
    end

    # Add an OTLP HTTP log destination for this database.
    # Pass an https:// url and optionally options: {"headers" => {...}} for
    # providers that require header-based authentication (e.g. Grafana, New Relic, Datadog).
    # Returns a hash for the log destination.
    def add_otlp_log_destination(name:, url:, headers: {})
      add_log_destination(name:, type: "otlp", url:, options: {"headers" => headers})
    end

    # Add a syslog (RFC 5424 over TLS) log destination for this database.
    # Pass a tcp://host:port url and optionally options: {"structured_data" => {...}} for
    # providers that require SD-based authentication (e.g. Mezmo, Papertrail).
    # Returns a hash for the log destination.
    def add_syslog_log_destination(name:, host:, port: 6514, structured_data: {})
      url = "tcp://#{host}:#{port}"
      add_log_destination(name:, type: "syslog", url:, options: {"structured_data" => structured_data})
    end

    # Delete the log destination with the given id.  Returns nil.
    def delete_log_destination(ld_id)
      check_no_slash(ld_id, "invalid log destination id format")
      adapter.delete(_path("/log-destination/#{ld_id}"))

      self[:log_destinations]&.delete_if { it[:id] == ld_id }

      nil
    end

    # Delete the metric destination with the given id.  Returns nil.
    def delete_metric_destination(md_id)
      check_no_slash(md_id, "invalid metric destination id format")
      adapter.delete(_path("/metric-destination/#{md_id}"))

      self[:metric_destinations]&.delete_if { it[:id] == md_id }

      nil
    end

    # Modify attributes of the database.
    def modify(ha_type: nil, size: nil, storage_size: nil, tags: nil)
      if tags
        tags = tags.map { |key, value| {key:, value:} }
      end
      params = {ha_type:, size:, storage_size:, tags:}
      params.compact!
      merge_into_values(adapter.patch(_path, **params))
    end

    # Return the configuration hash for the PostgreSQL database.
    def config
      adapter.get(_path("/config"))[:pg_config]
    end

    # Return the pgbouncer configuration hash for the PostgreSQL database.
    def pgbouncer_config
      adapter.get(_path("/config"))[:pgbouncer_config]
    end

    def default_pg_config
      adapter.get(_path("/config"))[:default_pg_config]
    end

    # Update configuration hash for the PostgreSQL database.
    def update_config(**values)
      adapter.patch(_path("/config"), pg_config: values)[:pg_config]
    end

    # Update pgbouncer configuration hash for the PostgreSQL database.
    def update_pgbouncer_config(**values)
      adapter.patch(_path("/config"), pgbouncer_config: values)[:pgbouncer_config]
    end

    # Create a read replica of this database, with the given name.
    def create_read_replica(name, **params)
      Postgres._convert_tags_in_params_from_hash_to_array(params)
      Postgres.new(adapter, adapter.post(_path("/read-replica"), name:, **params))
    end

    # Promote this database from a read replica to a primary.
    def promote_read_replica
      merge_into_values(adapter.post(_path("/promote-read-replica")))
    end

    # Set the maintenance window. start_hour is the start hour (0-23), or nil to
    # unset the window. days is an optional array of 3-letter lowercase day
    # names (e.g. ["mon", "wed"]).
    def set_maintenance_window(start_hour, days: nil)
      params = {}
      if start_hour
        params[:maintenance_window_start_at] = start_hour
      end
      if days
        params[:maintenance_window_days] = days
      end
      merge_into_values(adapter.post(_path("/set-maintenance-window"), params))
    end

    def set_backup_schedule(period_hours: nil, start_hour: :unchanged, retention_days: nil)
      params = {}
      params[:backup_period_hours] = period_hours if period_hours
      params[:backup_window_start_at] = start_hour unless start_hour == :unchanged
      params[:backup_retention_days] = retention_days if retention_days
      merge_into_values(adapter.post(_path("/set-backup-schedule"), params))
    end

    # Request primary to be recycled.
    # Returns self.
    def recycle
      merge_into_values(adapter.post(_path("/recycle")))
    end

    # Schedule a password reset for the database superuser (postgres) for the database.
    # Returns self.
    def reset_superuser_password(password)
      merge_into_values(adapter.post(_path("/reset-superuser-password"), password:))
    end

    # Schedule a restore of the database at the given restore_target time, to a new
    # database with the given name.  Returns a Postgres instance for the restored
    # database.
    def restore(name:, restore_target:, **params)
      Postgres._convert_tags_in_params_from_hash_to_array(params)
      Postgres.new(adapter, adapter.post(_path("/restore"), name:, restore_target:, **params))
    end

    # Schedule a major version upgrade of the database. Without target_version,
    # upgrades to the version that new databases get, or to the next major
    # version if the database is already at that version.
    def upgrade(target_version: nil)
      params = {}
      params[:target_version] = target_version if target_version
      merge_into_values(adapter.post(_path("/upgrade"), params))
    end

    # Cancel a failed major version upgrade of the database. The database
    # stays on its current version, and a new upgrade can then be started.
    def cancel_upgrade
      merge_into_values(adapter.post(_path("/upgrade/cancel")))
    end

    # Show the status of a major version upgrade of the database.
    def upgrade_status
      adapter.get(_path("/upgrade"))
    end

    # Represents one page of log results. Call next_page to retrieve the next page.
    class LogPage < Array
      attr_writer :postgres
      attr_accessor :next_page_args

      def next_page
        @postgres.logs(**@next_page_args) if @postgres && @next_page_args
      end
    end

    # Return a LogPage of log entries for this database. Accepts optional keyword
    # arguments: start, end (RFC3339 strings), stream_name, server_role, severity_level, query_pattern,
    # max_log_lines (1-500, default 50), and pagination_key for subsequent pages.
    def logs(start: nil, end: nil, stream_name: nil, server_role: nil, severity_level: nil, query_pattern: nil, max_log_lines: nil, pagination_key: nil)
      _logs(start:, end:, stream_name:, server_role:, severity_level:, query_pattern:, max_log_lines:, pagination_key:)
    end

    def backups
      adapter.get(_path("/backup"))[:items]
    end

    # Create temporary, read-only credentials for downloading backups directly from
    # object storage. Returns a hash with bucket, endpoint, region, access_key_id,
    # secret_access_key, session_token, and expiration.
    def create_backup_credentials
      adapter.post(_path("/backup-credentials"))
    end

    # Return an array of server hashes for this database.
    def servers
      adapter.get(_path("/servers"))[:items]
    end

    # Create a client certificate keypair with the given common name, expiring after duration seconds.
    # Returns a PEM string containing the certificate and key.
    def create_client_cert_keypair(common_name:, duration:)
      adapter.post(_path("/cert/create-client-keypair"), common_name:, duration:)
    end

    # Add a user to cert_auth_users. Returns a hash with :items key listing all cert auth users.
    def add_cert_auth_user(name)
      adapter.post(_path("/cert/add-auth-user"), name:)
    end

    # Remove a user from cert_auth_users. Returns a hash with :items key listing remaining cert auth users.
    def remove_cert_auth_user(name)
      adapter.post(_path("/cert/remove-auth-user"), name:)
    end

    private

    def _logs(**opts)
      result = adapter.get(_path("/logs"), opts)
      page = LogPage.new.replace(result[:logs] || [].freeze)
      if result[:pagination_key]
        opts[:pagination_key] = result[:pagination_key]
        page.postgres = self
        page.next_page_args = opts
      end
      page
    end

    def add_log_destination(name:, type:, url:, options: nil)
      params = {name:, type:, url:, options:}
      params.compact!
      ld = adapter.post(_path("/log-destination"), **params)

      self[:log_destinations]&.<<(ld)

      ld
    end
  end
end

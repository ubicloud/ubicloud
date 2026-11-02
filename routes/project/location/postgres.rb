# frozen_string_literal: true

class Clover
  hash_branch(:project_location_prefix, "postgres") do |r|
    r.get api? do
      postgres_list
    end

    r.on POSTGRES_RESOURCE_NAME_OR_UBID do |pg_name, pg_id|
      if pg_name
        r.post api? do
          check_visible_location
          postgres_post(pg_name)
        end

        filter = {Sequel[:postgres_resource][:name] => pg_name}
      else
        filter = {Sequel[:postgres_resource][:id] => pg_id}
      end

      filter[:location_id] = @location.id
      @pg = pg = @project.postgres_resources_dataset.first(filter)
      check_found_object(pg)

      r.get true do
        authorize("Postgres:view", pg)

        if api?
          response.headers["cache-control"] = "no-store"
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          r.redirect pg, "/overview"
        end
      end

      r.delete true do
        authorize("Postgres:delete", pg)
        DB.transaction do
          pg.incr_destroy
          audit_log(pg, "destroy")
        end

        if web?
          flash["notice"] = "PostgreSQL database scheduled for deletion."
          r.redirect @project, "/postgres"
        else
          204
        end
      end

      r.patch true do
        authorize("Postgres:edit", pg)
        check_cutoff
        handle_validation_failure("postgres/show") { @page = "resize" }

        if pg.read_replica?
          raise CloverError.new(400, "InvalidRequest", "Read replicas cannot be modified directly! Please modify the parent database instead.")
        end

        size = typecast_params.nonempty_str("size", pg.requested_vm_size).gsub("burstable", "hobby")
        storage_size = typecast_params.pos_int("storage_size", pg.requested_storage_size_gib)
        # Move a target only when its request changes, so that a client
        # resending the same request does not undo a storage auto-scale.
        target_vm_size = (size == pg.requested_vm_size) ? pg.target_vm_size : size
        target_storage_size_gib = (storage_size == pg.requested_storage_size_gib) ? pg.target_storage_size_gib : storage_size
        ha_type = typecast_params.nonempty_str("ha_type", pg.ha_type)
        tags = typecast_params.array(:Hash, "tags", pg.tags)
        init_script = typecast_params.nonempty_str("init_script") || pg.init_script&.init_script

        postgres_params = {
          "location" => pg.location,
          "family" => Option::POSTGRES_SIZE_OPTIONS[target_vm_size]&.family,
          "size" => target_vm_size,
          "storage_size" => target_storage_size_gib,
          "ha_type" => ha_type,
          "version" => pg.version,
        }

        validate_postgres_input(pg.name, postgres_params)

        if target_storage_size_gib < pg.representative_server.billed_storage_size_gib
          usage_gib = pg.observed_disk_usage_gib

          fail CloverError.new(400, "InvalidRequest", "Metrics unavailable right now to verify scale down safety", {}) unless usage_gib

          unless pg.storage_size_fits_usage?(target_storage_size_gib, usage_gib)
            fail Validation::ValidationFailed.new({storage_size: "Insufficient storage size is requested. It is only possible to reduce the storage size if the current usage is less than 80% of the requested size."})
          end
        end

        current_parsed_size = Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size]
        current_postgres_vcpu_count = pg.target_server_count * current_parsed_size.vcpu_count

        requested_parsed_size = Option::POSTGRES_SIZE_OPTIONS[postgres_params["size"]]
        requested_standby_count = Option::POSTGRES_HA_OPTIONS[postgres_params["ha_type"]].standby_count
        requested_postgres_vcpu_count = (requested_standby_count + 1) * requested_parsed_size.vcpu_count

        Validation.validate_vcpu_quota(@project, "PostgresVCpu", requested_postgres_vcpu_count - current_postgres_vcpu_count)

        current_vm_size = pg.target_vm_size
        current_storage_size_gib = pg.target_storage_size_gib
        current_ha_type = pg.ha_type
        current_standby_count = pg.target_standby_count
        resizing = current_vm_size != target_vm_size || current_storage_size_gib != target_storage_size_gib

        DB.transaction do
          pg.update_target_sizes_with_replicas(target_vm_size:, target_storage_size_gib:, ha_type:, tags:,
            requested_vm_size: size, requested_storage_size_gib: storage_size)

          if resizing
            # Moving the targets might undo an auto-scale, so clear the
            # auto-scale semaphores to let the next check act again if needed.
            pg.decr_storage_auto_scale_action_performed_80
            pg.decr_storage_auto_scale_action_performed_85
            pg.decr_storage_auto_scale_action_performed_90
          end

          if init_script
            if (pg_init_script = pg.init_script)
              pg_init_script.update(init_script:)
            else
              PostgresInitScript.create_with_id(pg, init_script:)
            end
          end
          audit_log(pg, "update")
        end

        if resizing
          postgres_action_log(pg, :postgres_scale,
            current_vm_size:, target_vm_size: pg.target_vm_size,
            current_storage_size_gib:, target_storage_size_gib: pg.target_storage_size_gib,
            current_vcpu_count: current_postgres_vcpu_count, target_vcpu_count: requested_postgres_vcpu_count)
        end

        if current_ha_type != pg.ha_type
          postgres_action_log(pg, :postgres_ha_change,
            current_ha_type:, target_ha_type: pg.ha_type,
            current_standby_count:, target_standby_count: pg.target_standby_count,
            vcpu_count: requested_parsed_size.vcpu_count, storage_size_gib: pg.target_storage_size_gib)
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = "'#{pg.name}' will be updated according to requested configuration"
          r.redirect path(@pg)
        end
      end

      r.rename pg, perm: "Postgres:edit", serializer: Serializers::Postgres, serializer_options: {detailed: true}, template_prefix: "postgres" do
        pg.incr_refresh_dns_record
        pg.incr_refresh_certificates unless pg.hostname_version == "v3"
        pg.server_incr("configure_metrics")
        pg.server_incr("configure_logs")
      end

      show_actions = if pg.read_replica?
        %w[overview connection charts networking config settings].freeze
      else
        %w[overview connection charts networking resize high-availability read-replica backup-restore config upgrade settings].freeze
      end
      r.show_object(pg, actions: show_actions, perm: "Postgres:view", template: "postgres/show")

      r.post "restart" do
        authorize("Postgres:edit", pg)
        DB.transaction do
          pg.server_incr("restart")
          audit_log(pg, "restart")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = "'#{pg.name}' will be restarted in a few seconds"
          r.redirect pg, "/settings"
        end
      end

      r.post web?, "add-aaaa-record" do
        authorize("Postgres:edit", pg)
        handle_validation_failure("postgres/show") { @page = "settings" }

        unless pg.can_add_aaaa_record?
          no_audit_log
          flash["error"] = "Cannot add AAAA record for this database"
          r.redirect pg, "/settings"
        end

        DB.transaction do
          pg.dns_zone.insert_record(record_name: pg.hostname, type: "AAAA", ttl: 10, data: pg.representative_server.vm.ip6_string)
          pg.dns_zone.delete_record(record_name: pg.private_hostname, type: "AAAA")
          if (private_ipv6 = pg.private_dns_records[:AAAA])
            pg.dns_zone.insert_record(record_name: pg.private_hostname, type: "AAAA", ttl: 10, data: private_ipv6)
          end
          pg.incr_refresh_dns_record
          audit_log(pg, "add_aaaa_record")
        end

        flash["notice"] = "The AAAA DNS record will be added in a few seconds"
        r.redirect pg, "/settings"
      end

      r.on api?, "firewall-rule" do
        r.is do
          r.get do
            authorize("Postgres:view", pg)
            firewall = postgres_require_customer_firewall!
            rules = pg.pg_firewall_rules(firewall:)

            {
              items: Serializers::PostgresFirewallRule.serialize(rules),
              count: rules.count,
            }
          end

          r.post do
            authorize("Postgres:edit", pg)
            fw = postgres_require_customer_firewall!

            parsed_cidr = Validation.validate_cidr(typecast_params.nonempty_str!("cidr")).to_s
            description = typecast_params.str("description")&.strip

            firewall_rule = nil
            DB.transaction do
              firewall_rule = fw.insert_firewall_rule(parsed_cidr, Sequel.pg_range(5432..5432), description:)
              audit_log(firewall_rule, "create", [fw, pg])

              firewall_rule2 = fw.insert_firewall_rule(parsed_cidr, Sequel.pg_range(6432..6432), description:)
              audit_log(firewall_rule2, "create", [fw, pg])
            end

            Serializers::PostgresFirewallRule.serialize(firewall_rule)
          end
        end

        r.is :ubid_uuid do |id|
          authorize(r.get? ? "Postgres:view" : "Postgres:edit", pg)
          firewall = postgres_require_customer_firewall!
          fwr = pg.pg_firewall_rule(id, firewall:)
          check_found_object(fwr)
          # The create inserts a row for each of ports 5432 and 6432, so a
          # PATCH or DELETE must act on the other row too.
          twins = pg.pg_firewall_rules_dataset(firewall:).where(cidr: fwr.cidr.to_s, protocol: fwr.protocol).exclude(port_range: fwr.port_range)

          r.get do
            Serializers::PostgresFirewallRule.serialize(fwr)
          end

          r.patch do
            current_cidr = fwr.cidr.to_s
            new_cidr = Validation.validate_cidr(typecast_params.nonempty_str("cidr") || fwr.cidr.to_s).to_s
            description = typecast_params.str("description")&.strip || fwr.description

            DB.transaction do
              DB.ignore_duplicate_queries do
                [fwr, *twins.all].each do |rule|
                  rule.update(cidr: new_cidr, description:)
                  audit_log(rule, "update")
                end
              end
              firewall.update_private_subnet_firewall_rules if current_cidr != new_cidr
            end

            Serializers::PostgresFirewallRule.serialize(fwr)
          end

          r.delete do
            DB.transaction do
              DB.ignore_duplicate_queries do
                [fwr, *twins.all].each do |rule|
                  rule.destroy
                  audit_log(rule, "destroy")
                end
              end
              firewall.update_private_subnet_firewall_rules
            end

            204
          end
        end
      end

      r.on api?, "private-link-service" do
        authorize("Postgres:view", pg)
        fail CloverError.new(404, "NotFound", "private link services are not enabled for this project") unless private_link_service_provider_enabled?(@location.provider)

        r.get true do
          pls = pg.private_link_service
          check_found_object(pls)
          authorize("PrivateLinkService:view", pls)
          Serializers::PrivateLinkService.serialize(pls, {detailed: true})
        end

        r.post true do
          authorize("Postgres:edit", pg)
          authorize("PrivateLinkService:create", @project)
          private_link_service_api_create(typecast_params.nonempty_str!("name"), pg.private_subnet, pg)
        end
      end

      r.on "metric-destination" do
        r.post true do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "charts" }

          url = typecast_params.nonempty_str!("url")
          if api?
            username = typecast_params.nonempty_str("username")
            password = typecast_params.nonempty_str("password")
            options = typecast_params.Hash("options")
          else
            username, password = typecast_params.nonempty_str!(["username", "metric-destination-password"])
          end

          Validation.validate_url(url)
          Validation.validate_metric_destination_auth(username, password, options)

          md = DB.transaction do
            md = PostgresMetricDestination.create(postgres_resource_id: pg.id, url:, username:, password:, options:)
            pg.server_incr("configure_metrics")
            audit_log(md, "create", pg)
            md
          end

          if api?
            Serializers::PostgresMetricDestination.serialize(md)
          else
            flash["notice"] = "Metric destination is created"
            r.redirect pg, "/charts"
          end
        end

        r.get api?, :ubid_uuid do |id|
          authorize("Postgres:view", pg)
          md = pg.metric_destinations_dataset[id:]
          check_found_object(md)
          Serializers::PostgresMetricDestination.serialize(md)
        end

        r.delete :ubid_uuid do |id|
          authorize("Postgres:edit", pg)

          if (md = pg.metric_destinations_dataset[id:])
            DB.transaction do
              md.destroy
              pg.server_incr("configure_metrics")
              audit_log(md, "destroy")
            end
          else
            no_audit_log
          end

          if web?
            flash["notice"] = "PostgreSQL metric destination deleted."
            r.redirect pg, "/charts"
          else
            204
          end
        end
      end

      r.on "log-destination" do
        r.post true do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "logs" }

          name, type = typecast_params.nonempty_str!(["name", "type"])
          url = if web?
            PostgresLogDestination.url_prefix(type) + typecast_params.nonempty_str!("url_suffix")
          else
            typecast_params.nonempty_str!("url")
          end
          (type == "otlp") ? Validation.validate_url(url) : Validation.validate_syslog_url(url)

          options = if web?
            if type == "otlp"
              keys = typecast_params.array(:str, "header_keys") || []
              values = typecast_params.array(:str, "header_values") || []
              result = {}
              keys.zip(values).each do |key, val|
                next if key.to_s.empty?
                result[key] = val.to_s
              end
              result.empty? ? nil : {"headers" => result}
            else
              sd_ids = typecast_params.array(:str, "structured_data_ids") || []
              sd_keys = typecast_params.array(:str, "structured_data_keys") || []
              sd_values = typecast_params.array(:str, "structured_data_values") || []
              result = {}
              sd_ids.zip(sd_keys, sd_values).each do |id, key, val|
                next if id.to_s.empty? || key.to_s.empty?
                (result[id] ||= {})[key] = val.to_s
              end
              result.empty? ? nil : {"structured_data" => result}
            end
          else
            opts = typecast_params.Hash("options")
            Validation.validate_log_destination_options(type, opts)
            opts
          end

          ld = DB.transaction do
            ld = PostgresLogDestination.create(postgres_resource_id: pg.id, name:, type:, url:, options:)
            pg.server_incr("configure_logs")
            audit_log(ld, "create", pg)
            ld
          end

          if api?
            Serializers::PostgresLogDestination.serialize(ld)
          else
            flash["notice"] = "Log destination is created"
            r.redirect pg, "/logs"
          end
        end

        r.get api?, :ubid_uuid do |id|
          authorize("Postgres:view", pg)
          ld = pg.log_destinations_dataset[id:]
          check_found_object(ld)
          Serializers::PostgresLogDestination.serialize(ld)
        end

        r.delete :ubid_uuid do |id|
          authorize("Postgres:edit", pg)

          if (ld = pg.log_destinations_dataset[id:])
            DB.transaction do
              ld.destroy
              pg.server_incr("configure_logs")
              audit_log(ld, "destroy")
            end
          else
            no_audit_log
          end

          if web?
            flash["notice"] = "PostgreSQL log destination deleted."
            r.redirect pg, "/logs"
          else
            204
          end
        end
      end

      r.post "read-replica" do
        authorize("Postgres:edit", pg)
        check_cutoff
        handle_validation_failure("postgres/show") { @page = "read-replica" }

        name = typecast_params.nonempty_str!("name")
        user_config = pg.user_config.merge(typecast_params.Hash("pg_config", {})).transform_values(&:to_s)
        pgbouncer_user_config = pg.pgbouncer_user_config.merge(typecast_params.Hash("pgbouncer_config", {})).transform_values(&:to_s)
        tags = typecast_params.array(:Hash, "tags", [])

        Validation.validate_name(name)
        private_subnet_ipv4_range = postgres_private_subnet_ipv4_range(pg.location)

        Validation.validate_vcpu_quota(@project, "PostgresVCpu", Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].vcpu_count)
        unless pg.ready_for_read_replica?
          error_msg = "Parent server is not ready for read replicas. There are no backups, yet."
          fail CloverError.new(400, "InvalidRequest", error_msg)
        end

        validate_postgres_config(pg.version, user_config, pgbouncer_user_config, memory_gib: Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].memory_gib)

        replica = nil
        DB.transaction do
          pg.lock!
          Validation.validate_postgres_restart_sensitive_params(pg.version, user_config, parent: pg)

          replica = Prog::Postgres::PostgresResourceNexus.assemble(
            project_id: @project.id,
            location_id: pg.location_id,
            name:,
            target_vm_size: pg.target_vm_size,
            target_storage_size_gib: pg.target_storage_size_gib,
            ha_type: PostgresResource.ha_type_none,
            target_version: pg.version,
            parent_id: pg.id,
            user_config:,
            pgbouncer_user_config:,
            tags:,
            restore_target: nil,
            private_subnet_ipv4_range:,
            init_script: pg.init_script&.init_script,
          ).subject
          audit_log(pg, "create_replica", replica)
        end

        if api?
          Serializers::Postgres.serialize(replica, {detailed: true})
        else
          flash["notice"] = "'#{name}' will be ready in a few minutes"
          r.redirect replica, "/overview"
        end
      end

      r.post ["promote-read-replica", "promote"] do
        authorize("Postgres:edit", pg)
        handle_validation_failure("postgres/show") { @page = "settings" }

        unless pg.read_replica?
          error_msg = "Non read replica servers cannot be promoted."
          fail CloverError.new(400, "InvalidRequest", error_msg)
        end

        DB.transaction do
          pg.update(restore_target: Time.now)
          pg.representative_server.incr_promote_read_replica

          audit_log(pg, "promote_read_replica")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = "'#{pg.name}' will be promoted in a few minutes, please refresh the page"
          r.redirect pg, "/settings"
        end
      end

      r.post "restore" do
        authorize("Postgres:create", @project)
        authorize("Postgres:view", pg)
        check_cutoff
        handle_validation_failure("postgres/show") { @page = "backup_restore" }

        name, restore_target = typecast_params.nonempty_str!(["name", "restore_target"])
        user_config = pg.user_config.merge(typecast_params.Hash("pg_config", {})).transform_values(&:to_s)
        pgbouncer_user_config = pg.pgbouncer_user_config.merge(typecast_params.Hash("pgbouncer_config", {})).transform_values(&:to_s)
        tags = typecast_params.array(:Hash, "tags", pg.tags)

        Validation.validate_name(name)
        private_subnet_ipv4_range = postgres_private_subnet_ipv4_range(pg.location)

        Validation.validate_vcpu_quota(@project, "PostgresVCpu", Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].vcpu_count)

        validate_postgres_config(pg.version, user_config, pgbouncer_user_config, memory_gib: Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].memory_gib)

        restored = nil
        DB.transaction do
          restored = Prog::Postgres::PostgresResourceNexus.assemble(
            project_id: @project.id,
            location_id: pg.location_id,
            name:,
            target_vm_size: pg.target_vm_size,
            target_storage_size_gib: pg.target_storage_size_gib,
            target_version: pg.version,
            parent_id: pg.id,
            user_config:,
            pgbouncer_user_config:,
            tags:,
            restore_target:,
            private_subnet_ipv4_range:,
            init_script: pg.init_script&.init_script,
          ).subject
          audit_log(pg, "restore", restored)
        end

        if api?
          Serializers::Postgres.serialize(restored, {detailed: true})
        else
          flash["notice"] = "'#{name}' will be ready in a few minutes"
          r.redirect restored, "/overview"
        end
      end

      r.post "recycle" do
        authorize("Postgres:edit", pg)

        DB.transaction do
          pg.representative_server.incr_recycle_by_user_request
          audit_log(pg, "recycle")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = "'#{pg.name}' will be recycled soon"
          r.redirect pg, "/settings"
        end
      end

      r.post "reset-superuser-password" do
        authorize("Postgres:edit", pg)
        handle_validation_failure("postgres/show") { @page = "settings" }

        if pg.read_replica?
          raise CloverError.new(400, "InvalidRequest", "Superuser password cannot be updated for read replicas!")
        end

        password = typecast_params.str!("password")
        repeat_password = typecast_params.str!("repeat_password") if web?
        Validation.validate_postgres_superuser_password(password, repeat_password)

        DB.transaction do
          pg.update(superuser_password: password)
          # Per-instance: a dataset update would bypass column encryption
          pg.read_replicas.each { it.update(superuser_password: password) }
          pg.representative_server.incr_update_superuser_password
          audit_log(pg, "reset_superuser_password")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = "The superuser password will be updated in a few seconds"
          r.redirect pg, "/settings"
        end
      end

      backup_overlap_warning = -> { "Backups may run during the maintenance window. If maintenance occurs during this period, backup schedules may be delayed." if pg.backup_window_overlaps_maintenance_window? }

      r.post "set-maintenance-window" do
        authorize("Postgres:edit", pg)
        update_params = {maintenance_window_start_at: typecast_params.int("maintenance_window_start_at")}
        maintenance_window_days = typecast_params.array(:str, "maintenance_window_days")
        if @project.get_ff_postgres_enable_maintenance_window_days
          update_params[:maintenance_window_days_bitmask] = PostgresResource.maintenance_window_days_mask(maintenance_window_days)
        elsif maintenance_window_days&.any?
          raise CloverError.new(400, "InvalidRequest", "Maintenance window days are not enabled for this project.")
        end

        update_params[:maintenance_window_days_bitmask] = 0 if update_params[:maintenance_window_start_at].nil?

        DB.transaction do
          pg.update(**update_params)
          audit_log(pg, "set_maintenance_window")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = ["Maintenance window is #{"un" unless pg.maintenance_window_start_at}set", backup_overlap_warning.call].compact.join(". ")
          r.redirect pg, "/settings"
        end
      end

      r.post @project.get_ff_postgres_backup_schedule, "set-backup-schedule" do
        authorize("Postgres:edit", pg)
        handle_validation_failure("postgres/show") { @page = "settings" }

        unless pg.representative_server.primary?
          raise CloverError.new(400, "InvalidRequest", "Backup schedule can only be set on the primary database.")
        end

        update_params = typecast_params.convert!(skip_missing: true) do |tp|
          tp.int("backup_period_hours", 24)
          tp.int("backup_retention_days", 7)
          tp.int("backup_window_start_at")
        end.transform_keys(&:to_sym)

        if update_params.empty?
          raise CloverError.new(400, "InvalidRequest", "Must provide at least one of backup_period_hours, backup_window_start_at, or backup_retention_days.")
        end

        timeline = pg.representative_server.timeline
        if (period = update_params[:backup_period_hours])
          options = timeline.backup_period_hours_options(long_periods: @project.get_ff_postgres_backup_long_period)
          fail Validation::ValidationFailed.new({backup_period_hours: "must be one of #{options.join(", ")}"}) unless options.include?(period)
        end

        DB.transaction do
          timeline.update(update_params)
          timeline.incr_refresh_lifecycle_policy
          audit_log(pg, "set_backup_schedule")
        end

        if api?
          Serializers::Postgres.serialize(pg, {detailed: true})
        else
          flash["notice"] = ["Backup schedule is updated", backup_overlap_warning.call].compact.join(". ")
          r.redirect pg, "/settings"
        end
      end

      r.post "cancel-storage-auto-scale" do
        authorize("Postgres:edit", pg)

        if pg.cancel_storage_auto_scale
          audit_log(pg, "cancel_storage_auto_scale")
          flash["notice"] = "Storage auto-scale has been canceled. The operation will be rolled back."
        else
          flash["error"] = "Unable to cancel storage auto-scale. The operation may have already progressed too far."
        end

        r.redirect pg, "/settings"
      end

      r.get "ca-certificates" do
        authorize("Postgres:view", pg)
        handle_validation_failure("postgres/show") { @page = "connection" }

        unless (certs = pg.ca_certificates)
          message = if pg.uses_publicly_signed_certificates?
            "This database uses certificates from a public signed certificate authority"
          else
            "Certificate authority certificates for this database have not yet been generated"
          end
          raise CloverError.new(404, "NotFound", message)
        end

        response.attachment "#{pg.name}.pem"
        response.content_type = :pem
        certs
      end

      r.on api?, "cert" do
        authorize("Postgres:edit", pg)

        r.post "create-client-keypair" do
          common_name = typecast_params.nonempty_str!("common_name")
          duration = typecast_params.pos_int!("duration")

          if duration > 60 * 60 * 24 * 366 # cap duration to ~1 year
            raise CloverError.new(400, "InvalidRequest", "Certificate expiry should be less than 367 days.")
          elsif !common_name.match?(/\A[a-zA-Z0-9_-]{1,64}\z/)
            raise CloverError.new(400, "InvalidRequest", "Common Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters.")
          elsif %w[postgres ubi_replication].freeze.include?(common_name)
            raise CloverError.new(400, "InvalidRequest", "Common Name must not be postgres or ubi_replication.")
          end

          issuer_cert, issuer_key = pg.client_signing_key

          cert_key = Util.create_certificate(
            subject: "/C=US/O=None/CN=#{common_name}",
            extensions: ["keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=clientAuth"],
            duration:,
            issuer_cert:,
            issuer_key:,
          ).map(&:to_pem)

          audit_log(pg, "create_cert")

          response.headers["content-disposition"] = "attachment; filename=\"#{common_name}.pem\""
          response.content_type = :pem
          cert_key.join
        end

        r.post "add-auth-user" do
          name = typecast_params.nonempty_str!("name")
          Validation.validate_postgres_cert_auth_user_name(name)
          cert_auth_users = Sequel.pg_jsonb_op(:cert_auth_users)
          DB.transaction do
            n = pg.this
              .exclude(cert_auth_users.contains([name]))
              .update(cert_auth_users: cert_auth_users.concat([name]))
            if n == 1
              pg.server_incr("configure")
              audit_log(pg, "add_cert_auth_user")
              pg.refresh
            else
              no_audit_log
            end
          end
          {items: pg.cert_auth_users}
        end

        r.post "remove-auth-user" do
          name = typecast_params.nonempty_str!("name")
          cert_auth_users = Sequel.pg_jsonb_op(:cert_auth_users)
          DB.transaction do
            n = pg.this
              .where(cert_auth_users.contains([name]))
              .update(cert_auth_users: cert_auth_users - name)
            if n == 1
              pg.server_incr("configure")
              audit_log(pg, "remove_cert_auth_user")
              pg.refresh
            else
              no_audit_log
            end
          end
          {items: pg.cert_auth_users}
        end
      end

      r.get api?, "servers" do
        authorize("Postgres:view", pg)

        {
          items: Serializers::PostgresServer.serialize(pg.servers(eager: [:strand, :semaphores])),
          count: pg.servers.count,
        }
      end

      r.get api?, "backup" do
        authorize("Postgres:view", pg)

        backups = pg.timeline.backups.map do |backup|
          {
            key: backup.key,
            last_modified: backup.last_modified.utc.iso8601,
          }
        end

        {
          items: backups,
          count: backups.count,
        }
      end

      r.post "backup-credentials" do
        authorize("Postgres:view", pg)

        if (message = pg.backup_download_unavailable_message)
          raise CloverError.new(400, "InvalidRequest", message)
        end

        timeline = pg.timeline
        credentials =
          begin
            timeline.create_download_credentials
          rescue Aws::STS::Errors::AccessDenied
            # Writer users created before this feature shipped lack sts:GetFederationToken;
            # their policy needs a refresh before downloads work (see aws_setup_blob_storage).
            raise CloverError.new(400, "InvalidRequest", "Backup downloads are not yet available for this database. Please contact support if this persists.")
          end
        audit_log(pg, "create_backup_credentials")

        response_data = {
          bucket: timeline.bucket_name,
          endpoint: timeline.blob_storage_endpoint,
          region: timeline.walg_config_region,
          access_key_id: credentials[:access_key_id],
          secret_access_key: credentials[:secret_access_key],
          session_token: credentials[:session_token],
          expiration: credentials[:expiration].utc.iso8601,
        }

        if api?
          response_data
        else
          @backup_credentials = response_data
          @page = "backup-restore"
          view "postgres/show"
        end
      end

      r.get "metrics", r.accepts_json? do
        authorize("Postgres:view", pg)

        metrics_response(Metrics::POSTGRES_METRICS, pg.ubid, PostgresServer.victoria_metrics_client)
      end

      r.get "logs" do
        authorize("Postgres:view", pg)

        begin
          start_time, end_time = typecast_params.nonempty_str(%w[start end].freeze)
          now = Time.now.utc
          start_time ||= (now - 60 * 30).strftime("%FT%T%:z")
          start_time = Validation.validate_rfc3339_datetime_str(start_time, "start")

          end_time ||= now.strftime("%FT%T%:z")
          end_time = Validation.validate_rfc3339_datetime_str(end_time, "end")

          if end_time <= start_time
            raise CloverError.new(400, "InvalidRequest", "End time must be after start time")
          end

          if start_time.to_i < now.to_i - 7 * 24 * 60 * 60
            raise CloverError.new(400, "InvalidRequest", "Cannot query logs older than 7 days")
          end

          if end_time.to_i - start_time.to_i > 24 * 60 * 60
            raise CloverError.new(400, "InvalidRequest", "Maximum time range for log queries is 24 hours")
          end

          max_log_lines = typecast_params.pos_int("max_log_lines") || 50
          if max_log_lines > 500
            raise CloverError.new(400, "InvalidRequest", "Maximum limit is 500")
          end

          stream_name = typecast_params.nonempty_str("stream_name")
          query_pattern = typecast_params.nonempty_str("query_pattern")
          server_role = typecast_params.nonempty_str("server_role")
          severity_level = typecast_params.nonempty_str("severity_level")
          pagination_key = typecast_params.nonempty_str("pagination_key")

          if web?
            stream_name = "postgres" if typecast_params.str("stream_name").nil?
            server_role = "primary" if typecast_params.str("server_role").nil?
          end

          if query_pattern
            raise CloverError.new(400, "InvalidRequest", "query_pattern must be less than 200 chars") if query_pattern.length > 200
          end

          unless (parseable_client = ParseableResource.client_for_project(Config.postgres_service_project_id))
            raise CloverError.new(400, "NotFound", "Log aggregation is not enabled for this instance")
          end

          ds = DB.from(Sequel.identifier(pg.ubid))
            .no_auto_parameterize
            .select(:log_id, :time_unix_nano, :stream, :severity_text, :body, :instance, :server_role, :remote_host_port, :dbname, :pid, :user)
            .exclude(log_id: nil)
            .reverse(:log_id)
            .limit(max_log_lines + 1)

          ds = ds.where(stream: stream_name) if stream_name
          ds = ds.where(server_role:) if server_role
          ds = ds.where(severity_text: severity_level.upcase) if severity_level
          ds = ds.where(Sequel.like(:message, "%#{ds.escape_like(query_pattern)}%")) if query_pattern
          ds = ds.where { log_id < pagination_key } if pagination_key

          sql = ds.sql

          start_str = start_time.iso8601
          end_str = end_time.iso8601

          begin
            rows = parseable_client.query(sql, start_time: start_str, end_time: end_str)
          rescue Parseable::Client::Error => e
            Clog.emit("Could not query Parseable", {error: e.message})
            raise CloverError.new(503, "ServiceUnavailable", "Log service is temporarily unavailable. Please try again in a few moments.")
          end

          has_more = rows.count > max_log_lines
          rows.pop if has_more
          rows.reverse!

          result = {logs: rows.map { |row|
            context = {
              remote_host_port: row["remote_host_port"],
              dbname: row["dbname"],
              pid: row["pid"],
              user: row["user"],
            }.compact

            entry = {
              timestamp: row["time_unix_nano"] + "Z",
              stream_name: row["stream"],
              severity_level: row["severity_text"],
              message: row["body"],
              server_ubid: row["instance"],
              server_role: row["server_role"],
            }
            entry[:context] = context unless context.empty?
            entry
          }}

          result[:pagination_key] = rows.first["log_id"] if has_more
        rescue CloverError => e
          raise unless web?
          @logs_error = e.message
        end

        if web?
          @logs_start = start_time.iso8601
          @logs_end = end_time.iso8601
          @stream_name = stream_name
          @server_role = server_role
          @severity_level = severity_level
          @query_pattern = query_pattern
          @max_log_lines = max_log_lines

          if result
            @logs = result[:logs]
            @pagination_key = result[:pagination_key]
          end
          response.headers["cache-control"] = "no-store"
          @page = "logs"
          view "postgres/show"
        else
          result
        end
      end

      r.is "config" do
        r.get do
          authorize("Postgres:view", pg)

          {
            pg_config: pg.user_config.transform_values(&:to_s),
            pgbouncer_config: pg.pgbouncer_user_config.transform_values(&:to_s),
            default_pg_config: pg.representative_server.configure_hash[:configs],
          }
        end

        r.on method: [:post, :patch] do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "config" }

          if web?
            pg_keys = typecast_params.array(:str, "pg_config_keys") || []
            pg_values = typecast_params.array(:str, "pg_config_values") || []
            pg_config = config_hash_from_kvs(pg_keys, pg_values)

            pgbouncer_keys = typecast_params.array(:str, "pgbouncer_config_keys") || []
            pgbouncer_values = typecast_params.array(:str, "pgbouncer_config_values") || []
            pgbouncer_config = config_hash_from_kvs(pgbouncer_keys, pgbouncer_values)
          elsif r.patch?
            pg_config = pg.user_config.merge(typecast_params.Hash("pg_config") || {})
            pgbouncer_config = pg.pgbouncer_user_config.merge(typecast_params.Hash("pgbouncer_config") || {})
          else
            pg_config = typecast_params.Hash!("pg_config")
            pgbouncer_config = typecast_params.Hash!("pgbouncer_config")
          end

          # A PATCH deletes a key by sending null. Store values as strings,
          # since a POST may send numbers and older rows may hold them.
          pg_config = pg_config.compact.transform_values(&:to_s)
          pgbouncer_config = pgbouncer_config.compact.transform_values(&:to_s)

          validate_postgres_config(pg.version, pg_config, pgbouncer_config, memory_gib: Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].memory_gib)

          old_pg_config = DB.transaction do
            parent = pg.parent
            parent&.lock!
            pg.lock!
            Validation.validate_postgres_restart_sensitive_params(pg.version, pg_config, parent:, children: pg.read_replicas)

            old_config = pg.user_config.transform_values(&:to_s)
            pg.update(user_config: pg_config, pgbouncer_user_config: pgbouncer_config)

            pg.server_incr("configure")

            audit_log(pg, "update_config")

            old_config
          end

          validator = Validation::PostgresConfigValidator.new(pg.version)
          restart_requiring_changed_params = (pg_config.keys | old_pg_config.keys).select { |k|
            validator.requires_restart?(k) && pg_config[k] != old_pg_config[k]
          }

          if api?
            response = {
              pg_config: pg.user_config,
              pgbouncer_config: pg.pgbouncer_user_config,
            }
            response[:message] = "The changes in the following parameters require a database restart to take effect: #{restart_requiring_changed_params.join(", ")}. You can restart the database by using the restart endpoint." unless restart_requiring_changed_params.empty?
            response
          else
            flash["notice"] = if restart_requiring_changed_params.any?
              "Configuration updated successfully. The changes in the following parameters require a database restart to take effect: #{restart_requiring_changed_params.join(", ")}. You can restart the database by clicking the 'Restart' button in the 'Settings' page."
            else
              "Configuration updated successfully."
            end

            r.redirect pg, "/config"
          end
        end
      end

      r.is "upgrade" do
        r.get api? do
          # api-only route, web GET upgrade route handled by r.show_object call earlier in route
          authorize("Postgres:view", pg)

          if pg.target_version == pg.version
            raise CloverError.new(400, "InvalidRequest", "Database is not upgrading")
          end

          Serializers::PostgresUpgrade.serialize(pg)
        end

        r.post do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "upgrade" }

          # A request for the version we already target must be answered
          # before validation, else a client that resends a request whose
          # response was lost would be refused, since by then the database
          # is waiting for convergence. A retryable failed upgrade is
          # retried instead.
          retrying = pg.upgrade_retryable?
          target_version = typecast_params.nonempty_str("target_version") if api?
          if target_version == pg.target_version && !retrying
            no_audit_log
            next Serializers::PostgresUpgrade.serialize(pg)
          end

          Validation.validate_postgres_upgrade(pg) unless retrying
          next_version = (pg.version.to_i + 1).to_s
          if target_version && target_version != next_version
            fail Validation::ValidationFailed.new({target_version: "Database can only be upgraded to the next version, #{next_version}"})
          end

          read_replica_count = DB.transaction do
            if retrying
              pg.retry_upgrade
              count = pg.read_replicas_dataset.count
            else
              pg.update(target_version: next_version)
              count = pg.read_replicas_dataset.update(target_version: pg.target_version)
            end
            audit_log(pg, "upgrade")
            count
          end

          postgres_action_log(pg, :postgres_upgrade,
            current_version: pg.version, target_version: pg.target_version, read_replica_count:)

          if api?
            Serializers::PostgresUpgrade.serialize(pg)
          else
            flash["notice"] = retrying ? "Database upgrade retry requested" : "Database upgrade started successfully"
            r.redirect pg, "/upgrade"
          end
        end
      end
    end
  end
end

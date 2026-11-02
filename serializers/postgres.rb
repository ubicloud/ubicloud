# frozen_string_literal: true

class Serializers::Postgres < Serializers::Base
  def self.serialize_internal(pg, options = {})
    base = {
      id: pg.ubid,
      name: pg.name,
      state: pg.display_state,
      location: pg.display_location,
      vm_size: pg.vm_size,
      target_vm_size: pg.target_vm_size,
      storage_size_gib: pg.storage_size_gib,
      target_storage_size_gib: pg.target_storage_size_gib,
      size: pg.requested_vm_size,
      storage_size: pg.requested_storage_size_gib,
      target_version: pg.target_version,
      version: pg.version,
      ha_type: pg.ha_type,
      target_server_count: pg.target_server_count,
      flavor: PostgresResource::STANDARD_FLAVOR,
      ca_certificates: pg.ca_certificates,
      maintenance_window_start_at: pg.maintenance_window_start_at,
      maintenance_window_days: pg.maintenance_window_day_names,
      read_replica: !!pg.read_replica?,
      parent: pg.parent&.path,
      fallback_active: pg.representative_server.fallback_active?,
      tags: pg.tags || [],
      created_at: pg.created_at.iso8601,
    }

    if options[:detailed]
      firewall = pg.customer_firewall
      base.merge!(
        connection_string: pg.connection_string,
        private_connection_string: pg.private_connection_string,
        username: "postgres",
        password: pg.superuser_password,
        hostname: pg.hostname,
        primary: pg.representative_server.primary?,
        private_subnet_id: pg.private_subnet.ubid,
        firewall_id: firewall&.ubid,
        firewall_rules: Serializers::PostgresFirewallRule.serialize(pg.pg_firewall_rules(firewall:)),
        metric_destinations: pg.metric_destinations.map { {id: it.ubid, auth_methods: it.auth_methods, username: it.username, url: it.url} },
        read_replicas: Serializers::Postgres.serialize(pg.read_replicas),
        log_destinations: pg.log_destinations.map { {id: it.ubid, name: it.name, type: it.type, url: it.url} },
        pg_config: pg.user_config.transform_values(&:to_s),
        pgbouncer_config: pg.pgbouncer_user_config.transform_values(&:to_s),
      )

      if pg.timeline && pg.representative_server.primary?
        begin
          base[:earliest_restore_time] = pg.timeline.earliest_restore_time&.utc&.iso8601
        rescue => ex
          Clog.emit("Failed to get earliest restore time", Util.exception_to_hash(ex))
        end
        base[:latest_restore_time] = pg.timeline.latest_restore_time.utc.iso8601

        if pg.project.get_ff_postgres_backup_schedule
          base[:backup_period_hours] = pg.timeline.backup_period_hours
          base[:backup_window_start_at] = pg.timeline.backup_window_start_at
          base[:backup_retention_days] = pg.timeline.backup_retention_days
          base[:latest_backup_started_at] = pg.timeline.latest_backup_started_at&.utc&.iso8601
          base[:next_backup_at] = pg.timeline.next_backup_slot_at&.utc&.iso8601
        end
      end
    end

    base
  end
end

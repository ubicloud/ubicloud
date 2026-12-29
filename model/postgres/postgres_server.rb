# frozen_string_literal: true

require "base64"
require "tmpdir"
require "uri"
require_relative "../../model"
require_relative "../../lib/net_ssh"

class PostgresServer < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :resource, class: :PostgresResource
  many_to_one :timeline, class: :PostgresTimeline
  many_to_one :vm, read_only: true

  plugin ResourceMethods
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :initial_provisioning, :refresh_certificates, :update_superuser_password, :checkup,
    :restart, :configure, :fence, :unfence, :planned_take_over, :unplanned_take_over, :configure_metrics,
    :destroy, :recycle, :recycle_lagging_read_replica, :recycle_unavailable_server, :recycle_by_user_request,
    :promote_read_replica, :refresh_walg_credentials, :configure_s3_new_timeline, :lockout, :use_physical_slot,
    :configure_logs, :ignore_instance_size_mismatch, :install_rhizome, :unarchive, :send_failover_notification,
    :switch_timeline_on_promote, :hold_lockout, :force_take_over, :old_primary_blocked, :upgrade_failed, :retired
  include HealthMonitorMethods
  include MetricsTargetMethods

  def self.victoria_metrics_client
    VictoriaMetricsResource.client_for_project(Config.postgres_service_project_id)
  end

  def before_destroy
    super
    lsn_monitor_ds.delete
    disk_usage_monitor_ds.delete
  end

  def aws?
    (vm || timeline).location.aws?
  end

  def provider_dispatcher_group_name
    # detach_s3_policy dispatches after the resource row is gone
    # (PostgresResourceNexus#wait_children_destroyed deletes it before server
    # strands finish), so fall back to the vm.
    (resource || vm).location.provider_dispatcher_group_name
  end

  def max_wal_size_gib
    (storage_size_gib * 4 / 100).clamp(5, 256)
  end

  def configure_hash
    configs = {
      "listen_addresses" => "'*'",
      "max_connections" => "500",
      "superuser_reserved_connections" => "3",
      "shared_buffers" => "#{vm.memory_gib * 1024 / 4}MB",
      "work_mem" => "#{[vm.memory_gib / 8, 1].max}MB",
      "maintenance_work_mem" => "#{vm.memory_gib * 1024 / 16}MB",
      "max_parallel_workers" => "4",
      "max_parallel_workers_per_gather" => "2",
      "max_parallel_maintenance_workers" => "2",
      "min_wal_size" => "80MB",
      "max_wal_size" => "#{max_wal_size_gib}GB",
      "wal_keep_size" => "96MB",
      "wal_compression" => "lz4",
      "default_toast_compression" => "lz4",
      "recovery_init_sync_method" => "syncfs",
      "random_page_cost" => "1.1",
      "effective_cache_size" => "#{vm.memory_gib * 1024 * 3 / 4}MB",
      "effective_io_concurrency" => "200",
      "tcp_keepalives_count" => "4",
      "tcp_keepalives_idle" => "2",
      "tcp_keepalives_interval" => "2",
      "ssl" => "on",
      "ssl_min_protocol_version" => "TLSv1.3",
      "ssl_ca_file" => "'/etc/ssl/certs/ca.crt'",
      "ssl_cert_file" => "'/etc/ssl/certs/server.crt'",
      "ssl_key_file" => "'/etc/ssl/certs/server.key'",
      "log_timezone" => "'UTC'",
      "log_directory" => "'pg_log'",
      "log_filename" => "'postgresql-%a.log'",
      "log_truncate_on_rotation" => "true",
      "log_rotation_age" => "1440",
      "logging_collector" => "on",
      "log_destination" => "'stderr'",
      "log_line_prefix" => "'%m [%p:%l] (%x,%v): host=%r,db=%d,user=%u,app=%a,client=%h '",
      "timezone" => "'UTC'",
      "lc_messages" => "'C.UTF-8'",
      "lc_monetary" => "'C.UTF-8'",
      "lc_numeric" => "'C.UTF-8'",
      "lc_time" => "'C.UTF-8'",
      "shared_preload_libraries" => "'pg_cron,pg_stat_statements'",
      "cron.use_background_workers" => "on",
    }

    # VM-size-scaled autovacuum defaults. Everything here is reloadable on every
    # supported version except where noted below.
    validator = Validation::PostgresConfigValidator.new(version)
    naptime = case vm.vcpus when 0..3 then "60s" else "30s" end
    configs.merge!(
      "autovacuum_vacuum_cost_delay" => "2ms",
      "autovacuum_vacuum_cost_limit" => (vm.vcpus * 50).clamp(200, 2400).to_s,
      "autovacuum_naptime" => naptime,
    )

    # Raising the worker count needs a restart before PostgreSQL 18, so there we
    # leave it at the version default rather than writing a value that would sit
    # dormant until an unrelated restart picked it up.
    scale_workers = !validator.requires_restart?("autovacuum_max_workers")
    max_workers = scale_workers ? vm.vcpus.clamp(3, 8) : Integer(validator.default("autovacuum_max_workers"))
    configs["autovacuum_max_workers"] = max_workers.to_s if scale_workers

    # Ceiling per worker, so the workers that do run stay within 1/4 of VM memory
    # together. Sized off the count in effect for this version, not the scaled
    # one, so pre-18 servers are not left with less than they inherit from
    # maintenance_work_mem today.
    configs["autovacuum_work_mem"] = "#{vm.memory_gib * 1024 / 4 / max_workers}MB"

    # Introduced in PostgreSQL 18; earlier versions refuse to start on it.
    if validator.valid_config?("autovacuum_vacuum_max_threshold")
      configs["autovacuum_vacuum_max_threshold"] = "50000000"
    end

    if version.to_i >= 17
      configs["allow_alter_system"] = "off"
    end

    # ubuntu-2204 ships with OpenSSL 3.0, which does not support X25519MLKEM768.
    if version.to_i >= 18 && image_family != "ubuntu-2204"
      configs["ssl_groups"] = "'X25519MLKEM768:X25519:prime256v1'"
    end

    caught_up_standbys = nil
    if timeline.blob_storage
      configs[:archive_mode] = "on"
      configs[:archive_timeout] = PostgresTimeline::WAL_ARCHIVE_TIMEOUT_SECONDS.to_s
      configs[:archive_command] = doing_pitr? ? "''" : "'/usr/bin/walg-daemon-client /tmp/wal-g wal-push %f'"

      if primary?
        caught_up_standbys = resource.servers.select { it.standby? && it.synchronization_status == "ready" }
        unless synchronous_standbys.empty?
          configs[:synchronous_standby_names] = "'ANY 1 (#{synchronous_standbys.map(&:ubid).join(",")})'"
        end
        if version.to_i >= 17
          configs[:synchronized_standby_slots] = "'#{caught_up_standbys.map(&:ubid).join(",")}'"
        end
      end

      if standby?
        configs[:primary_conninfo] = "'#{resource.replication_connection_string(application_name: ubid)}'"
        configs[:primary_slot_name] = "'#{ubid}'" if physical_slot_ready_id == resource.representative_server.id
        configs["wal_keep_size"] = (vm.family == "burstable") ? "512MB" : "2GB"
      end

      if doing_pitr? && resource.restore_target
        # unarchive_set? path skips this: archive tail can sit inside an
        # unarchived segment, making a target LSN unreachable. recovery.signal
        # terminates when WAL is exhausted, then promotes.
        configs[:recovery_target_time] = "'#{resource.restore_target.strftime("%F %T.%6N %z")}'"
      end

      if standby? || doing_pitr?
        configs[:restore_command] = "'/usr/bin/wal-g wal-fetch %f %p --config /etc/postgresql/wal-g.env'"
      end

      add_provider_configs(configs)
    end

    private_subnet = vm.user_nic.private_subnet
    {
      configs:,
      user_config:,
      pgbouncer_user_config: resource.pgbouncer_user_config,
      physical_slots: caught_up_standbys&.map(&:ubid),
      private_subnets: [{
        net4: private_subnet.net4.to_s,
        net6: private_subnet.net6.to_s,
      }],
      cert_auth_users: resource.cert_auth_users,
      identity: resource.identity,
      hosts: "#{resource.representative_server.vm.private_ipv4} #{resource.private_hostname}",
      pgbouncer_instances: (vm.vcpus / 2.0).ceil.clamp(1, 8),
      metrics_config:,
      disk_throughput_baseline_mbps:,
      strict_overcommit: !resource.skip_strict_memory_overcommit_set?,
      lockout: hold_lockout_set?,
    }
  end

  def synchronous_standbys
    return [] unless primary? && timeline.blob_storage && resource.needs_sync_replication?

    ready = resource.servers.select { it.standby? && it.synchronization_status == "ready" }
    staying = ready.reject { it.destroy_set? || it.destroying_set? }
    staying.empty? ? ready : staying
  end

  def tracked_synchronous_standbys
    synchronous_standby_names_overridden? ? [] : synchronous_standbys
  end

  def synchronous_standby_names_overridden?
    resource.user_config.key?("synchronous_standby_names")
  end

  def synchronous_commits_provable?
    resource.needs_sync_replication? && !read_replica? && !synchronous_standby_ids.nil?
  end

  def synchronous_standby_flushed?(standby_ids, lsn)
    names = standby_ids.map { UBID.to_ubid(it) }
    !run_query(DB[:pg_stat_replication]
      .where(application_name: names, sync_state: %w[sync quorum])
      .where { flush_lsn >= lsn }
      .select(:application_name)).empty?
  end

  def user_config
    config = resource.user_config
    if !primary? && config["default_transaction_isolation"]&.include?("serializable")
      config = config.merge("default_transaction_isolation" => "repeatable read")
    end
    if (requested = config["ubicloud.shared_memory_percent"])
      max = Validation.postgres_max_shared_memory_percent(vm.memory_gib)
      config = config.merge("ubicloud.shared_memory_percent" => max.to_s) if Integer(requested) > max
    end
    config
  end

  def disk_throughput_baseline_mbps
    DISK_THROUGHPUT_BASELINE_MBPS.fetch(resource.location.provider, 100)
  end

  RESTART_SENSITIVE_PARAMS = %w[max_connections max_worker_processes max_wal_senders max_prepared_transactions max_locks_per_transaction].freeze

  def self.restart_sensitive_params
    RESTART_SENSITIVE_PARAMS
  end

  def replication_parent_server
    if is_representative
      # This server can only have a replication parent if this server is the
      # primary for a read replica.
      resource.parent&.representative_server
    else
      resource.representative_server
    end
  end

  # Servers that replay this server's WAL (HA standbys and read replicas).
  # Only the resource's representative feeds downstream consumers.
  def replication_child_servers
    return [] unless is_representative
    (resource.servers.reject { it.is_representative || it.retired_set? } + resource.read_replicas.map(&:representative_server)).compact
  end

  def restart_sensitive_target_values
    validator = Validation::PostgresConfigValidator.new(version)
    config = resource.user_config
    RESTART_SENSITIVE_PARAMS.to_h { |param| [param, Integer(config[param] || validator.default(param))] }
  end

  def restart_sensitive_running_values
    rows = begin
      run_query(DB[:pg_settings].where(name: RESTART_SENSITIVE_PARAMS).select(:name, :setting)).split("\n")
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to fetch restart sensitive running values", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
      return nil
    end

    values = rows.to_h do |row|
      name, setting = row.split(",")
      [name, setting.to_i]
    end
    return nil unless RESTART_SENSITIVE_PARAMS.all? { |param| values.key?(param) }
    values
  end

  def restart_sensitive_params_safe?
    targets = restart_sensitive_target_values

    if (parent = replication_parent_server) && (parent_running = parent.restart_sensitive_running_values)
      return false unless RESTART_SENSITIVE_PARAMS.all? { |param| targets[param] >= parent_running[param] }
    end

    replication_child_servers.each do |child|
      next unless (child_running = child.restart_sensitive_running_values)
      return false unless RESTART_SENSITIVE_PARAMS.all? { |param| child_running[param] >= targets[param] }
    end

    true
  end

  def trigger_failover(mode:, switch_timeline: false, lockout: false)
    unless is_representative
      Clog.emit("Cannot trigger failover on a non-representative server", {ubid:})
      return false
    end

    if mode == "planned" && !ready_for_planned_failover?
      Clog.emit("Planned failover waiting for the primary to settle", {ubid:, label: strand.label})
      return false
    end

    unless (standby = failover_target(mode:))
      Clog.emit("No suitable standby found for failover", {ubid:})
      return false
    end

    standby.incr_switch_timeline_on_promote if switch_timeline
    standby.incr_hold_lockout if lockout
    standby.send(:"incr_#{mode}_take_over")
    true
  end

  def ready_for_planned_failover?
    return !unfence_set? if strand.label == "wait_in_fence"

    strand.label == "wait" && !unfence_set? && !restart_set? && !configure_set?
  end

  def display_state
    label = strand.label
    return "restarting" if label == "wait" && restart_set?
    return "running" if label == "wait"
    return "unavailable" if label == "unavailable"
    return "deleting" if retired_set?
    return "failing_over" if FAILOVER_LABELS.include?(label)
    return "synchronizing" if ["wait_catch_up", "wait_synchronization"].include?(label)
    return "deleting" if ["destroy", "wait_children_destroy", "destroy_vm_and_pg"].include?(label)
    return "creating" if initial_provisioning_set?
    "updating"
  end

  def primary?
    timeline_access == "push"
  end

  def standby?
    timeline_access == "fetch" && !doing_pitr?
  end

  def doing_pitr?
    !resource.representative_server.primary?
  end

  def read_replica?
    resource.read_replica?
  end

  def storage_size_gib
    vm.vm_storage_volumes.reject(&:boot).sum(&:size_gib)
  end

  def billed_storage_size_gib
    storage_size_gib
  end

  def data_volume_size_mismatch?
    storage_size_gib != resource.data_volume_size_gib
  end

  def fallback_active?
    ignore_instance_size_mismatch_set?
  end

  def fallback_eligible?
    return false unless vm.location.aws?
    return false unless resource.project.get_ff_postgres_instance_type_fallback
    return false if recycle_by_user_request_set?
    true
  end

  def needs_recycling?
    # explicit recycle request
    return true if retired_set? || recycle_set? || recycle_lagging_read_replica_set? || recycle_unavailable_server_set? || recycle_by_user_request_set?
    # instance size or storage mismatch
    return true if (vm.display_size.gsub("burstable", "hobby") != resource.target_vm_size && !ignore_instance_size_mismatch_set?) || data_volume_size_mismatch?
    # version mismatch
    return true if version != resource.target_version
    # image family drift
    return true if image_family != resource.target_image_family

    false
  end

  def lsn_caught_up
    return true if primary? || (read_replica? && resource.parent.nil?)

    parent_server = if read_replica?
      resource.parent.representative_server
    else
      resource.representative_server
    end

    (parent_lsn = parent_server.last_known_lsn) && (lsn = last_known_lsn) && lsn_diff(parent_lsn, lsn) < catch_up_lag_threshold(parent_server)
  end

  def catch_up_lag_threshold(parent_server)
    (parent_server.vm.vcpus * 64).clamp(128, 1024) * 1024 * 1024
  end

  def current_lsn
    run_query(DB.select(last_lsn_expression), user: "ubi_monitoring", dbname: "ubi_admin")
  end

  def data_disk_usage(raise_on_error: false)
    vm.sshable.cmd("df --output=used /dat | tail -n 1").strip.to_i
  rescue
    raise if raise_on_error
    0
  end

  def disk_usage_percent
    Integer(vm.sshable.cmd("df --output=pcent /dat | tail -n 1").strip.delete("%"), 10)
  end

  def lsn_monitor_ds
    DB[:postgres_lsn_monitor].where(postgres_server_id: id)
  end

  def last_known_lsn
    lsn_monitor_ds.get(:last_known_lsn)
  end

  DISK_USAGE_MAX_AGE_SECONDS = 15 * 60

  def disk_usage_monitor_ds
    DB[:postgres_disk_usage_monitor].where(postgres_server_id: id)
  end

  def observed_disk_usage_percent(max_age: DISK_USAGE_MAX_AGE_SECONDS)
    disk_usage_monitor_ds.where { observed_at > Time.now - max_age }.get(:data_disk_usage_percent)
  end

  def failover_target(mode: "unplanned")
    if mode == "planned" && (upgraded = upgraded_successor)
      return upgraded.accepts_writes? ? upgraded : nil
    end

    standbys = resource.servers.reject { it.is_representative }

    candidates = if mode == "planned"
      standbys.select { it.strand.label == "wait" && !it.needs_recycling? }
    else
      standbys.select { it.image_family == image_family && it.can_take_over_unplanned? }
    end

    if mode == "planned" && !read_replica?
      ready = candidates.select { it.physical_slot_ready_id == resource.representative_server.id }
      if ready.empty? && candidates.any?
        Clog.emit("Planned failover waiting for physical slot ready", {ubid:, standby_count: candidates.count})
      end
      candidates = ready

      if candidates.any? && strand.label != "wait_in_fence"
        candidates = candidates.select { follows_closely?(it) }
        Clog.emit("Planned failover waiting for a streaming standby", {ubid:}) if candidates.empty?
      end
    end

    if candidates.empty?
      if mode == "unplanned" && !read_replica? && (catching_up = standbys.find { it.strand.label == "wait_catch_up" })
        resource.page_failover_blocked("no standby is ready, set force_take_over on #{catching_up.ubid} to promote it with what it has if #{ubid} is certainly down")
      end
      return
    end

    must_prove = mode == "unplanned" && synchronous_commits_provable?
    observed = must_prove ? candidates | synchronous_standby_servers : candidates
    readable_lsns = observed.to_h { [it.id, it.wal_position] }.compact
    lsns = fenced_standby_lsns.to_h.merge(readable_lsns)

    target = candidates
      .select { readable_lsns[it.id] }
      .max_by {
        slot_score = (it.physical_slot_ready_id == resource.representative_server.id) ? 1 : 0
        recycle_score = it.needs_recycling? ? 0 : 1
        type_score = it.fallback_active? ? 0 : 1
        rank_score = Option.postgres_family_rank(it.vm.family)
        [lsn2int(lsns[it.id]), slot_score, recycle_score, type_score, rank_score]
      }

    if must_prove && (reason = unproven_take_over_reason(target, lsns))
      Clog.emit("Unplanned failover cannot be proven safe", {unproven_failover: {resource_ubid: resource.ubid, primary_ubid: ubid, reason:, lsns: lsns.transform_keys { |id| UBID.to_ubid(id) }}})
      resource.page_failover_blocked("#{reason}, set force_take_over on a standby to promote it with what it has")
      return
    end

    return if target.nil?

    if resource.ha_type == PostgresResource::HaType::ASYNC
      if (reason = excessive_loss_reason(lsns[target.id]))
        resource.page_failover_blocked("#{reason}, set force_take_over on #{target.ubid} to promote it with what it has") if mode == "unplanned"
        return
      end
    end

    if mode == "planned"
      missing = unsynced_logical_failover_slots(target)
      unless missing.empty?
        Clog.emit("Planned failover waiting for logical slot sync", {ubid:, standby: target.ubid, missing_slots: missing})
        return
      end
    end

    target
  end

  def upgraded_successor
    return unless strand.label == "wait_in_fence"

    resource.servers.find { !it.is_representative && it.primary? && it.version.to_i > version.to_i && it.strand.label == "wait" }
  end

  def accepts_writes?
    run_query("SELECT pg_is_in_recovery()", statement_timeout: 3, timeout: 5) == "f"
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to check whether an upgraded server accepts writes", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    false
  end

  def can_take_over_unplanned?
    ["wait", "wait_synchronization"].include?(strand.label) && (read_replica? || synchronization_status == "ready")
  end

  PLANNED_FAILOVER_MAX_LAG_BYTES = 80 * 1024 * 1024

  def follows_closely?(standby)
    lag = run_query(DB[:pg_stat_replication].where(application_name: standby.ubid, state: "streaming").select(Sequel.function(:pg_wal_lsn_diff, Sequel.function(:pg_current_wal_lsn), :flush_lsn).as(:lag)))
    !lag.empty? && Float(lag) <= PLANNED_FAILOVER_MAX_LAG_BYTES
  end

  def received_all_wal?(fenced_primary)
    control_data = fenced_primary.control_data
    end_lsn = control_data[/^Latest checkpoint location: +(\h+\/\h+)$/, 1] if control_data[CLUSTER_STATE_RE, 1] == "shut down"
    return [false, "#{fenced_primary.ubid} was not shut down cleanly"] unless end_lsn

    position = wal_position
    return [nil, "cannot read the position of #{ubid}"] unless position

    lsn = position.split("/", 2).last
    complete = lsn_diff(lsn, end_lsn) > 0
    Clog.emit("Compared a standby with a fenced primary", {standby_after_fence: {ubid:, lsn:, primary_ubid: fenced_primary.ubid, primary_checkpoint_lsn: end_lsn, complete:}})
    [complete, ("#{ubid} received WAL up to #{lsn}, but #{fenced_primary.ubid} was shut down at #{end_lsn}" unless complete)]
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to compare a standby with a fenced primary", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    [nil, "cannot read where #{fenced_primary.ubid} was shut down"]
  end

  CLUSTER_STATE_RE = /^Database cluster state: +(.+)$/

  def control_data
    vm.sshable.cmd("sudo -u postgres /usr/lib/postgresql/:version/bin/pg_controldata -D /dat/:version/data", version:, timeout: 15)
  end

  def return_note
    return unless retired_set?

    primary = resource.representative_server
    note = "The previous primary #{ubid} is kept. Set force_take_over on it to go back to it without what #{primary.ubid} has written since it took over. #{primary.ubid} is deleted then"
    return note unless strand.stack.first["return_failed"]

    "#{note}. This was tried already, but #{ubid} did not answer for 3 minutes"
  end

  MAX_ASYNC_FAILOVER_LOSS_BYTES = 80 * 1024 * 1024 # ~5 WAL files

  MAX_LSN_AGE_AT_OUTAGE_SECONDS = 90

  def excessive_loss_reason(position)
    primary_lsn, observed_at = lsn_monitor_ds.get([:last_known_lsn, :observed_at])
    return "the last position of #{ubid} is not known" unless primary_lsn && observed_at

    outage_detected_at = semaphores_dataset.where(name: "checkup").all.map(&:set_at).min || Time.now
    age = (outage_detected_at - observed_at).to_i
    return "the last position of #{ubid} was read #{age} seconds before the outage was detected" if age > MAX_LSN_AGE_AT_OUTAGE_SECONDS

    lag = lsn_diff(primary_lsn, position.split("/", 2).last)
    "the best standby is #{lag / (1024 * 1024)} MB behind #{ubid}" if lag > MAX_ASYNC_FAILOVER_LOSS_BYTES
  end

  SYNCHRONOUS_QUORUM = 1

  def synchronous_standby_servers
    resource.servers.select { synchronous_standby_ids.include?(it.id) }
  end

  def unproven_take_over_reason(standby, lsns)
    unknown_ids = synchronous_standby_ids - lsns.keys
    unless unknown_ids.size < SYNCHRONOUS_QUORUM
      return "cannot read the position of #{unknown_ids.map { UBID.to_ubid(it) }.join(", ")}, which may have commits #{ubid} acknowledged"
    end
    return "no standby can take over" unless standby

    ahead_id = (synchronous_standby_ids & lsns.keys).find { lsn_diff(lsns[it], lsns[standby.id]) > 0 }
    "#{UBID.to_ubid(ahead_id)} is ahead of #{standby.ubid}, but cannot take over" if ahead_id
  end

  def being_built?
    !is_representative && (initial_provisioning_set? || ["wait_catch_up", "wait_synchronization"].include?(strand.label))
  end

  def add_fenced_standby_lsns(lsns)
    update(fenced_standby_lsns: Sequel.pg_jsonb_wrap(this.for_update.get(:fenced_standby_lsns).to_h.merge(lsns)))
  end

  def filter_fenced_standby_lsns
    lsns = this.for_update.get(:fenced_standby_lsns).to_h.select { |server_id, _| yield server_id }
    update(fenced_standby_lsns: lsns.empty? ? nil : Sequel.pg_jsonb_wrap(lsns))
  end

  def follow_new_primary(old_primary:, new_primary:)
    incr_old_primary_blocked unless old_primary_blocked_set?

    hosts_expr = "s/^.* #{Regexp.escape(resource.private_hostname)}$/#{new_primary.vm.private_ipv4} #{resource.private_hostname}/"
    vm.sshable.cmd("echo :setting | sudo tee /etc/postgresql/:version/main/conf.d/210-cut-off.conf > /dev/null && { sudo pkill -HUP -u postgres -f :postmaster || true; } && sudo ip route replace unreachable :old_primary_ip && sudo sed -i :hosts_expr /etc/hosts && sudo sync /etc/hosts && { sudo pkill -TERM -f '^postgres: .*walreceiver' || true; }",
      setting: "restore_command = ''", version:, postmaster: postmaster_pattern, old_primary_ip: old_primary.vm.private_ipv4_string, hosts_expr:, timeout: 10)
    true
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to cut a standby off the old primary", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    false
  end

  def unblock_old_primary
    hosts_line = "#{resource.representative_server.vm.private_ipv4} #{resource.private_hostname}"
    vm.sshable.cmd("grep -qxF :hosts_line /etc/hosts && sudo rm -f /etc/postgresql/:version/main/conf.d/210-cut-off.conf && { sudo pkill -HUP -u postgres -f :postmaster || true; } && sudo ip -4 route flush type unreachable",
      hosts_line:, version:, postmaster: postmaster_pattern, timeout: 10)
    unless is_representative || resource.representative_server.streaming_to?(self)
      vm.sshable.cmd("sudo pkill -TERM -f '^postgres: .*walreceiver' || true", timeout: 10)
    end
    decr_old_primary_blocked
  end

  def resume_archive
    vm.sshable.cmd("sudo rm -f /etc/postgresql/:version/main/conf.d/210-cut-off.conf && { sudo pkill -HUP -u postgres -f :postmaster || true; }",
      version:, postmaster: postmaster_pattern, timeout: 5)
  end

  def postmaster_pattern
    "^/usr/lib/postgresql/#{version}/bin/postgres "
  end

  def wal_position
    in_recovery, receive_lsn, lsn, wal_timeline = run_query(
      "SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), GREATEST(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()), (SELECT max(substr(name, 1, 8)) FROM pg_ls_waldir() WHERE name ~ '^[0-9A-F]{24}$')",
      statement_timeout: 3, timeout: 5,
    ).split(",")
    return if in_recovery != "t" || lsn.empty? || wal_timeline.to_s.empty?
    return if receive_lsn.empty? && !read_replica?

    "#{wal_timeline}/#{lsn}"
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to read the WAL position of a standby", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    nil
  end

  def fenced?
    !!strand.stack.first["lockout_succeeded"]
  end

  def streaming_to?(standby)
    run_query(DB[:pg_stat_replication].where(application_name: standby.ubid, state: "streaming").select(:application_name)) != ""
  end

  def diverged_from?(primary)
    history = primary.run_query("SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8), pg_read_file('pg_wal/' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8) || '.history', true)", statement_timeout: 3, timeout: 5)
    fork_lsns = history.scan(/(\d+)\t(\h+\/\h+)\t/).to_h { |timeline, lsn| [Integer(timeline, 10), lsn] }

    replay_lsn, wal_timeline = replay_position
    return false if replay_lsn.to_s.empty? || wal_timeline.to_s.empty? || wal_timeline == history[0, 8]
    return true unless (fork_lsn = fork_lsns[wal_timeline.hex])

    lsn_diff(replay_lsn, fork_lsn) > 0
  end

  def replay_position
    run_query(
      "SELECT pg_last_wal_replay_lsn(), (SELECT max(substr(name, 1, 8)) FROM pg_ls_waldir() WHERE name ~ '^[0-9A-F]{24}$')",
      statement_timeout: 3, timeout: 5,
    ).split(",")
  rescue Sshable::SshError
    raise unless postgres_stopped?

    data = control_data
    timeline_number = Integer(data[/^Min recovery ending loc's timeline: +(\d+)$/, 1], 10)
    [data[/^Minimum recovery ending location: +(\h+\/\h+)$/, 1], format("%08X", timeline_number)] unless timeline_number.zero?
  end

  def invalidated_logical_slots
    return {} if version.to_i < 17

    run_query("SELECT slot_name, invalidation_reason FROM pg_replication_slots WHERE slot_type = 'logical' AND NOT temporary AND invalidation_reason IS NOT NULL ORDER BY slot_name", user: "ubi_monitoring", dbname: "ubi_admin").split("\n").to_h { it.split(",") }
  end

  # PG17+: returns logical failover slot names from primary not yet caught up on standby.
  # A slot counts as synced only when its standby copy's confirmed_flush has reached the
  # primary's, otherwise pg_upgrade on a promoted standby rejects it for pending WAL.
  # Returns [] when the primary is fenced (stopped). Callers relying on this during
  # a fenced-primary failover (e.g. upgrade) must verify sync before the fence.
  # Invalidated slots are skipped. Slotsync does not sync them, and they cannot be used again.
  def unsynced_logical_failover_slots(standby)
    return [] if read_replica? || version.to_i < 17
    return [] if strand.label == "wait_in_fence"

    invalid_slots, primary_slots = run_query("SELECT slot_name, confirmed_flush_lsn, invalidation_reason FROM pg_replication_slots WHERE slot_type = 'logical' AND failover", user: "ubi_monitoring", dbname: "ubi_admin").split("\n").map { it.split(",") }.partition { it[2] }
    Clog.emit("Skipping invalidated logical failover slots", {ubid:, invalid_slots: invalid_slots.map(&:first)}) unless invalid_slots.empty?
    return [] if primary_slots.empty?

    synced = standby.run_query("SELECT slot_name, confirmed_flush_lsn FROM pg_replication_slots WHERE slot_type = 'logical' AND synced AND NOT temporary", user: "ubi_monitoring", dbname: "ubi_admin").split("\n").to_h { it.split(",") }
    primary_slots.reject { |name, lsn| synced[name] && lsn_diff(synced[name], lsn) >= 0 }.map(&:first)
  end

  def last_lsn_expression
    in_recovery_fn = (standby? && strand.label != "wait_catch_up") ? :pg_last_wal_receive_lsn : :pg_last_wal_replay_lsn
    Sequel.case(
      [[Sequel.function(:pg_is_in_recovery), Sequel.function(in_recovery_fn)]],
      Sequel.function(:pg_current_wal_lsn),
    )
  end

  def init_health_monitor_session
    FileUtils.rm_rf(health_monitor_socket_path)
    FileUtils.mkdir_p(health_monitor_socket_path, mode: 0o700)

    ssh_session = vm.sshable.start_fresh_session
    ssh_session.forward.local_socket(File.join(health_monitor_socket_path, ".s.PGSQL.5432"), "/var/run/postgresql/.s.PGSQL.5432")
    {
      ssh_session:,
      db_connection: nil,
    }
  end

  def init_metrics_export_session
    ssh_session = vm.sshable.start_fresh_session
    {
      ssh_session:,
    }
  end

  # A revoked privilege reads as "down" like any outage, but available? still
  # answers over SSH as postgres, so the checkup clears and nothing else ever
  # reports it. Match it here to tell the two apart.
  MONITORING_ACCESS_DENIED = /permission denied for database|CONNECT privilege|authentication failed for user "ubi_monitoring"|role "ubi_monitoring" does not exist/

  def check_pulse(session:, previous_pulse:)
    access_denied = false
    reading = begin
      session[:db_connection] ||= Sequel.connect(adapter: "postgres", host: health_monitor_socket_path, port: 5432, database: "ubi_admin", user: "ubi_monitoring", connect_timeout: 4, keep_reference: false)
      last_known_lsn = session[:db_connection].get(last_lsn_expression.as(:lsn))
      "up"
    rescue => ex
      access_denied = MONITORING_ACCESS_DENIED.match?(ex.message)
      "down"
    end
    pulse = aggregate_readings(previous_pulse:, reading:, data: {last_known_lsn:})

    # Kept outside the transaction below so that a failed update does not
    # abort it.
    if pulse[:reading] == "up"
      minute_tick = pulse[:reading_rpt] % 12 == 1
      if minute_tick
        session[:lsn_catch_up_in_progress] = lsn_catch_up_in_progress?
        session[:lsn_bounds_failover_loss] = lsn_bounds_failover_loss?
      end
      if minute_tick || session[:lsn_catch_up_in_progress] || session[:lsn_bounds_failover_loss]
        begin
          update_last_known_lsn(last_known_lsn)
        rescue Sequel::Error => ex
          Clog.emit("Failed to update last known lsn", {lsn_update_error: Util.exception_to_hash(ex, into: {ubid:, last_known_lsn:})})
        end
      end
    end

    DB.transaction do
      # A lost privilege freezes last_known_lsn, which blocks the async-HA
      # failover guard. configure re-applies the grant on the writable
      # primary, so ask for one heal at the detection threshold and page
      # only when the denial outlasts the heal window: a dropped role or a
      # read-only primary stays beyond configure's reach. Standbys neither
      # heal nor page: their denial replicates from the primary, which
      # detects and reports it itself.
      if access_denied && pulse[:reading_rpt] > 5 && primary?
        if pulse[:reading_rpt] == 6
          incr_configure
        elsif Time.now - pulse[:reading_chg] > 5 * 60
          Prog::PageNexus.assemble("Postgres monitoring lost its database privileges", ["PGMonitoringAccessDenied", id], ubid, resource_id: id, severity: "error")
        end
      elsif pulse[:reading] == "up"
        Page.from_tag_parts("PGMonitoringAccessDenied", id)&.incr_resolve
      end

      if pulse[:reading] == "down" && pulse[:reading_rpt] > 5 && Time.now - pulse[:reading_chg] > 30 && !reload.checkup_set?
        incr_checkup
      end
    end

    pulse
  end

  def lsn_catch_up_in_progress?
    !resource.servers_dataset.join(:strand, id: :id).where(label: "wait_catch_up").empty?
  end

  def lsn_bounds_failover_loss?
    !this.where(is_representative: true, resource_id: PostgresResource.exclude(ha_type: PostgresResource::HaType::NONE).select(:id)).empty?
  end

  def update_last_known_lsn(last_known_lsn)
    DB[:postgres_lsn_monitor]
      .insert_conflict(target: :postgres_server_id, update: {last_known_lsn:, observed_at: Sequel::CURRENT_TIMESTAMP})
      .insert(postgres_server_id: id, last_known_lsn:, observed_at: Sequel::CURRENT_TIMESTAMP)
  end

  def needs_event_loop_for_pulse_check?
    true
  end

  def health_monitor_socket_path
    @health_monitor_socket_path ||= File.join(Dir.tmpdir, "ubi-hm", "pg_#{ubid}")
  end

  def page_on_sshable_failure?
    super && !retired_set?
  end

  def lsn2int(lsn)
    lsn.split("/").map { it.rjust(8, "0") }.join.hex
  end

  def lsn_diff(lsn1, lsn2)
    lsn2int(lsn1) - lsn2int(lsn2)
  end

  def self.int2lsn(int)
    format("%X/%08X", int >> 32, int & 0xFFFFFFFF)
  end

  # psql reads a -d value that contains "=" or starts with a URI prefix as a
  # connection string. Database names are customer-controlled, so a caller
  # that connects to one passes it in as a quoted conninfo value.
  def self.conninfo(dbname)
    "dbname='#{dbname.gsub(/[\\']/) { "\\#{it}" }}'"
  end

  def run_query(query, user: "postgres", dbname: "postgres", statement_timeout: nil, session: nil, timeout: nil)
    if query.is_a?(Sequel::Dataset)
      query = query.no_auto_parameterize.sql
    elsif !query.frozen?
      raise NetSsh::PotentialInsecurity, "Interpolated string passed to PostgresServer#run_query at #{caller(1, 1).first}\nReplace string interpolation with a Sequel dataset."
    end

    opts = {user:, dbname:}
    opts[:statement_timeout] = statement_timeout if statement_timeout
    opts[:session] = session if session
    opts[:timeout] = timeout if timeout
    _run_query(query, **opts)
  end

  private def _run_query(query, user:, dbname:, statement_timeout: nil, session: nil, timeout: nil)
    opts = {stdin: query}
    opts[:session] = session if session
    opts[:timeout] = timeout if timeout
    if statement_timeout
      vm.sshable.cmd("PGOPTIONS=:pg_options psql -U :user -d :dbname -t --csv -v 'ON_ERROR_STOP=1'", pg_options: "-c statement_timeout=#{statement_timeout}s", user:, dbname:, **opts).chomp
    else
      vm.sshable.cmd("PGOPTIONS='-c statement_timeout=60s' psql -U :user -d :dbname -t --csv -v 'ON_ERROR_STOP=1'", user:, dbname:, **opts).chomp
    end
  end

  def export_metrics(session:, tsdb_client:)
    session[:export_count] ||= 0
    session[:export_count] += 1

    # Scrape before observing. Observations can be slow (e.g. the replica lag
    # query), and running them first can leave the session idle long enough to
    # go stale before the scrape.
    begin
      count = super
    rescue VictoriaMetrics::ClientError => export_error
      # Observe before re-raising; storage scaling needs fresh disk usage.
      nil
    end

    # Check archival, metrics backlog and disk usage every 12 exports. We do
    # this in metrics export rather than pulse check because the metrics export
    # session does not use an event loop. Calling exec! on an SSH session with
    # an active event loop is not thread-safe and leads to stuck sessions.
    if session[:export_count] % 12 == 1
      observe_data_disk_usage(session)
      observe_root_disk_usage(session)
      observe_archival_backlog(session)
      observe_wal_archive(session)
      observe_io_throttle(session)
      observe_metrics_backlog(session)
      observe_replica_lag(session)
    end

    raise export_error if export_error

    count
  end

  def metrics_config
    ignored_timeseries_patterns = [
      "pg_stat_user_tables_.*",
      "pg_statio_user_tables_.*",
    ]
    exclude_pattern = ignored_timeseries_patterns.join("|")
    query_params = {
      "match[]": "{__name__!~'#{exclude_pattern}'}",
    }
    query_str = URI.encode_www_form(query_params)
    additional_labels = resource.tags.to_h { |tag| ["pg_tags_label_#{tag["key"]}", tag["value"]] }
    additional_labels.merge!({
      location_id: UBID.to_ubid(resource.location_id),
      location_name: resource.location.name,
      location_provider: resource.location.provider,
      location_display_name: resource.location.display_name,
    })

    {
      endpoints: [
        "https://localhost:9090/federate?#{query_str}",
      ],
      max_file_retention: 120,
      interval: "15s",
      additional_labels:,
      metrics_dir: "/home/ubi/postgres/metrics",
      project_id: Config.postgres_service_project_id,
    }
  end

  def logs_config
    destinations = [managed_parseable_destination].compact
    resource.log_destinations.each do |ld|
      destinations << {type: ld.type, url: ld.url, options: ld.options}
    end

    {
      instance: ubid,
      server_role: primary? ? "primary" : "standby",
      version:,
      resource_name: resource.name,
      resource_id: resource.ubid,
      log_destinations: destinations,
      cloudwatch_auth_region: (vm.location.name if aws_cloudwatch_logs?),
      guardduty_region: (vm.location.name if aws_cloudwatch_logs?),
    }
  end

  def aws_cloudwatch_logs?
    timeline.aws? && resource.project.get_ff_aws_cloudwatch_logs
  end

  def managed_parseable_destination
    common_headers = {"X-P-Stream" => resource.ubid, "X-P-Log-Source" => "otel-logs"}
    if (override = Config.parseable_endpoint_override)
      {type: "otlp", url: override, options: {"encoding" => "json", "headers" => common_headers}}
    elsif (pr = ParseableResource.for_project(Config.postgres_service_project_id)) && (ps = pr.servers.first) && (password = resource.parseable_password)
      headers = {
        "Authorization" => "Basic " + Base64.strict_encode64("#{resource.ubid}:#{password}"),
        **common_headers,
      }
      options = {"encoding" => "json", "headers" => headers}
      options["ca_bundle"] = pr.root_certs
      {type: "otlp", url: ps.endpoint, options:}
    end
  end

  def stopped_in_recovery?
    return false unless postgres_stopped?

    ["in archive recovery", "shut down in recovery"].include?(control_data[CLUSTER_STATE_RE, 1])
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to check whether a standby was promoted", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    false
  end

  def postgres_stopped?
    unit_state = vm.sshable.cmd("systemctl show --property ActiveState --value postgresql@:version-main", version:, timeout: 15).strip
    ["inactive", "failed"].include?(unit_state)
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to check whether Postgres is stopped", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
    false
  end

  def lockout_reversible?
    return false if superseded? || interface_removed?

    vm.vm_host ? running_on_host? : vm.sshable.available?
  end

  def can_be_kept?
    return true if strand.label == "wait_in_fence"

    fenced? && !resource.lockout_mechanisms.intersect?(%w[detach_nic delete_nic])
  end

  def interface_removed?
    !!strand.stack.first["interface_removed"]
  end

  def superseded?
    is_representative && this.get(:synchronization_status) != "ready"
  end

  def running_on_host?
    vm.vm_host.sshable.cmd("systemctl show --property ActiveState --value :unit", unit: vm.inhost_name, timeout: 5).strip == "active"
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
    false
  end

  def undo_lockout
    restore_host_link if vm.vm_host
    set_autostart(true)
  end

  def restore_host_link
    host_sshable = vm.vm_host.sshable
    vm_name = vm.inhost_name
    interface = "vetho#{vm_name}"

    host_sshable.cmd("timeout 10 sudo ip link set :interface up", interface:, timeout: 15)
    host_sshable.cmd("sudo ip route replace :net4 dev :interface", net4: vm.ip4.to_s, interface:, timeout: 15) if vm.ip4
    mac = host_sshable.cmd("sudo ip netns exec :vm_name cat /sys/class/net/vethi:vm_name/address", vm_name:, timeout: 15).strip
    host_sshable.cmd("sudo ip route replace :net6 via :gateway dev :interface", net6: vm.ephemeral_net6.to_s, gateway: self.class.mac_to_ipv6_link_local(mac), interface:, timeout: 15)
    vm.decr_keep_link_down
  end

  def prepare_start_without_clients
    vm.sshable.cmd("sudo rm -f /dat/:version/data/standby.signal && { sudo postgres/bin/lockout-hba :version || true; } && sudo grep -q 'LOCKOUT MODE' /etc/postgresql/:version/main/pg_hba.conf", version:, timeout: 15)
    set_autostart(true)
  end

  def close_client_ports
    change_client_ports_table(<<~NFT)
      table inet closed_client_ports {
        chain forward {
          type filter hook forward priority -10; policy accept;
          tcp dport { 5432, 6432 } drop
        }
      }
    NFT
  end

  def open_client_ports
    change_client_ports_table("")
  end

  def change_client_ports_table(definition)
    vm.vm_host.sshable.cmd("sudo ip netns exec :vm_name nft --file -", vm_name: vm.inhost_name, timeout: 15,
      stdin: "table inet closed_client_ports;\ndelete table inet closed_client_ports;\n#{definition}")
  end

  def self.mac_to_ipv6_link_local(mac)
    eui = mac.split(":").map(&:hex)
    eui.insert(3, 0xff, 0xfe)
    eui[0] ^= 0x02
    "fe80::#{eui.each_slice(2).map { |pair| pair.map { format("%02x", it) }.join }.join(":")}"
  end

  def stop_all_versions
    vm.sshable.cmd("echo disabled | sudo tee /etc/postgresql/*/main/start.conf > /dev/null && sudo sync /etc/postgresql/*/main/start.conf && sudo systemctl stop 'postgresql@*'", timeout: 60)
  end

  def set_autostart(enabled)
    vm.sshable.cmd("echo :mode | sudo tee /etc/postgresql/:version/main/start.conf > /dev/null && sudo sync /etc/postgresql/:version/main/start.conf",
      mode: enabled ? "auto" : "disabled", version:, timeout: 15)
  end

  LOCKOUT_LABELS = ["lockout", "wait_lockout_attempt", "wait_locked_out"].freeze

  def lockout_called_off?
    requested = lockout_set?(cached: false)
    !requested && !LOCKOUT_LABELS.include?(Strand[id].label)
  end

  def taking_over?
    unplanned_take_over_set? || planned_take_over_set? || (FAILOVER_LABELS.include?(strand.label) && !(retired_set? && LOCKOUT_LABELS.include?(strand.label)))
  end

  # Fenced for a planned failover or major version upgrade, or locked out by an
  # unplanned one.
  def fenced_or_locked_out?
    fence_set? || lockout_set? || FENCE_LABELS.include?(strand.label)
  end

  # wait_catch_up drops the initial_provisioning semaphore before the catch up
  # finishes, so that the monitor starts recording last_known_lsn for the server.
  # That leaves a server replaying the WAL backlog of its backup under the
  # monitor, legitimately far behind the server it follows.
  def catching_up?
    CATCH_UP_LABELS.include?(strand.label)
  end

  def switch_to_new_timeline(parent_id: timeline.id)
    # We have to stop wal-g before updating the timeline to avoid WAL files
    # being pushed to the old bucket.
    vm.sshable.cmd("sudo systemctl stop wal-g") if timeline.blob_storage
    previous_timeline = timeline
    # Without a parent the database stays the same (upgrade, failover), so it
    # keeps its setting. Otherwise it is a new database (restore, fork, promoted
    # read replica) and takes the project default.
    backup_from_standby = parent_id.nil? ? previous_timeline.backup_from_standby : !!resource.project.get_ff_postgres_backup_from_standby_default
    update(
      timeline_id: Prog::Postgres::PostgresTimelineNexus.assemble(location_id: resource.location_id, parent_id:, backup_schedule: previous_timeline.backup_schedule, backup_from_standby:).id,
      timeline_access: "push",
      synchronization_status: "ready",
    )

    detach_s3_policy(previous_timeline)
    increment_s3_new_timeline
    refresh_walg_credentials
  end

  def refresh_walg_credentials
    return if timeline.blob_storage.nil?

    walg_config = timeline.generate_walg_config(version, self)
    vm.sshable.cmd("sudo -u postgres tee /etc/postgresql/wal-g.env > /dev/null", stdin: walg_config)
    refresh_walg_blob_storage_credentials
    write_walg_service_overrides
    vm.sshable.cmd("sudo systemctl restart wal-g")
  end

  def write_walg_service_overrides
    vm.sshable.cmd("sudo mkdir -p /etc/systemd/system/wal-g.service.d")
    vm.sshable.write_file("/etc/systemd/system/wal-g.service.d/stop-timeout.conf", "[Service]\nTimeoutStopSec=5s\n")
    write_walg_daemon_env
    vm.sshable.cmd("sudo systemctl daemon-reload")
  end

  def walg_credentials_ready?
    return true if timeline.blob_storage.nil?

    vm.sshable.cmd("sudo -u postgres /usr/bin/wal-g st check read --config /etc/postgresql/wal-g.env")
    true
  rescue Sshable::SshError
    false
  end

  def install_rhizome
    Strand.create(prog: "InstallRhizome", label: "start", stack: [{subject_id: vm.id, target_folder: "postgres"}])
  end

  def observe_archival_backlog(session)
    oldest_pending = session[:ssh_session].exec!(
      "sudo -iu postgres find /dat/:version/data/pg_wal/archive_status -name '*.ready' -printf '%f\\n' | sort | head -1",
      version:,
    ).strip
    oldest_pending = nil if oldest_pending.empty?

    result = session[:ssh_session].exec!(
      "sudo find /dat/:version/data/pg_wal/archive_status -name '*.ready' | wc -l",
      version:,
    )
    archival_backlog = Integer(result.strip, 10)

    now = Time.now
    previous_oldest = session[:previous_oldest_pending_wal]
    previous_time = session[:previous_archival_check_time]
    session[:previous_oldest_pending_wal] = oldest_pending
    session[:previous_archival_check_time] = now

    if archival_backlog > archival_backlog_threshold
      if should_page_for_archival_backlog?(archival_backlog, oldest_pending, previous_oldest, now, previous_time)
        disk_usage_percent = session[:disk_usage_percent] || 0
        severity = (disk_usage_percent >= 85) ? "error" : "warning"
        Prog::PageNexus.assemble("#{ubid} archival backlog high",
          ["PGArchivalBacklogHigh", id], ubid,
          resource_id: id, severity:, extra_data: {archival_backlog:, disk_usage_percent:})
      end
    elsif archival_backlog < archival_backlog_threshold * 0.8
      Page.from_tag_parts("PGArchivalBacklogHigh", id)&.incr_resolve
    end
  rescue => ex
    Clog.emit("Failed to observe archival backlog", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
  end

  def observe_wal_archive(session)
    return unless reload.primary? && timeline.blob_storage

    archived_until = session[:ssh_session].exec!(
      "sudo find /dat/:version/data/pg_wal/archive_status -name '*.ready' -printf '%T@\\n' | sort -n | head -n 1; date +%s",
      version:,
    ).split.first
    timeline.update_archived_until([Time.at(Float(archived_until)), Time.now].min)
  rescue => ex
    Clog.emit("Failed to observe WAL archive", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
  end

  def should_page_for_archival_backlog?(archival_backlog, current_oldest_pending_wal, previous_oldest_pending_wal, now, previous_time)
    return true if archival_backlog > archival_backlog_threshold * 2
    return true unless previous_oldest_pending_wal && current_oldest_pending_wal && previous_time

    bytes_archived = lsn_diff(wal2lsn(current_oldest_pending_wal), wal2lsn(previous_oldest_pending_wal))
    elapsed_seconds = now - previous_time
    return true if elapsed_seconds <= 0

    (bytes_archived / elapsed_seconds.to_f) < MIN_ARCHIVAL_RATE_BYTES_PER_SEC
  end

  def wal2lsn(filename)
    # WAL filename format: TTTTTTTTXXXXXXXXYYYYYYYY.ready
    # TTTTTTTT = timeline (ignored for LSN)
    # XXXXXXXX = high 32 bits
    # YYYYYYYY = segment number (multiply by 16MB segment size for byte offset)
    name = filename.delete_suffix(".ready")
    high = name[8, 8]
    segment = name[16, 8].to_i(16)
    low = format("%X", segment * 16 * 1024 * 1024)
    "#{high}/#{low}"
  end

  def archival_backlog_threshold
    # To make the threshold adaptive to storage size, we set it as percent of
    # the storage size as WAL file count based on the allocated storage size,
    # capped to 1000 to avoid high thresholds on large storage sizes.
    archival_backlog_threshold_percent = 5
    archival_backlog_threshold_count = 1000
    [(storage_size_gib * 1024 / (16 * 100)) * archival_backlog_threshold_percent, archival_backlog_threshold_count].min
  end

  def metrics_backlog_page_tag
    "PGMetricsBacklogHigh"
  end

  def observe_io_throttle(session)
    # Make sure either the IO throttle file does not exist or if it exists, it
    # has been updated in the last minute.
    io_throttle_file = "/sys/fs/cgroup/system.slice/system-postgresql.slice/postgresql@#{version}-main.service/throttled/io.max"
    result = session[:ssh_session].exec!("stat -c '%Y' :io_throttle_file 2>/dev/null || echo missing; date +%s", io_throttle_file:).strip.split("\n")
    io_max_stat, vm_now_unix = result
    if io_max_stat != "missing"
      io_max_mtime = Time.at(Integer(io_max_stat, 10))
      vm_now = Time.at(Integer(vm_now_unix, 10))
      if vm_now - io_max_mtime > 120
        Prog::PageNexus.assemble("#{ubid} I/O throttle stale",
          ["PGIOThrottleStale", id], ubid,
          resource_id: id, severity: "warning", extra_data: {io_max_mtime:})
      else
        Page.from_tag_parts("PGIOThrottleStale", id)&.incr_resolve
        Clog.emit("I/O throttle applied", {postgres_server_id: id, io_max_mtime:})
      end
    end
  end

  def observe_data_disk_usage(session)
    disk_usage_percent = session[:ssh_session].exec!("df --output=pcent /dat | tail -n 1").strip.delete("%").to_i
    session[:disk_usage_percent] = disk_usage_percent
    DB[:postgres_disk_usage_monitor]
      .insert_conflict(target: :postgres_server_id, update: {data_disk_usage_percent: disk_usage_percent, observed_at: Sequel::CURRENT_TIMESTAMP})
      .insert(postgres_server_id: id, data_disk_usage_percent: disk_usage_percent, observed_at: Sequel::CURRENT_TIMESTAMP)
    if reload.primary?
      if (disk_usage_percent >= 77 || resource.storage_auto_scale_action_performed_80_set? || resource.storage_auto_scale_canceled_set?) && !resource.check_disk_usage_set?
        resource.incr_check_disk_usage
      end
    elsif disk_usage_percent >= 95
      Prog::PageNexus.assemble("High disk usage on non-primary PG server (#{disk_usage_percent}%)", ["PGDiskUsageHigh", id], ubid, resource_id: id, severity: "warning", extra_data: {disk_usage_percent:})
    else
      Page.from_tag_parts("PGDiskUsageHigh", id)&.incr_resolve
    end
  rescue => ex
    Clog.emit("Failed to observe data disk usage", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
  end

  def observe_root_disk_usage(session)
    root_disk_usage_percent = session[:ssh_session].exec!("df --output=pcent / | tail -n 1").strip.delete("%").to_i
    if root_disk_usage_percent >= 90
      Prog::PageNexus.assemble("High root disk usage on PG server (#{root_disk_usage_percent}%)", ["PGRootDiskUsageHigh", id], ubid, resource_id: id, severity: primary? ? "error" : "warning", extra_data: {root_disk_usage_percent:})
    else
      Page.from_tag_parts("PGRootDiskUsageHigh", id)&.incr_resolve
    end
  rescue => ex
    Clog.emit("Failed to observe root disk usage", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
  end

  def observe_replica_lag(session)
    if primary? || catching_up? || (read_replica? && resource.parent.nil?)
      resolve_replica_lag(session)
      return
    end

    parent_server = read_replica? ? resource.parent.representative_server : resource.representative_server
    return unless (primary_lsn = parent_server.last_known_lsn)

    in_recovery, replay_lsn, replay_age = run_query("SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn(), EXTRACT(EPOCH FROM (NOW() - pg_last_xact_replay_timestamp()))::int", user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5, session: session[:ssh_session]).split(",")

    if in_recovery == "f"
      resolve_replica_lag(session)
      return
    end

    return if replay_lsn.to_s.empty?

    byte_lag = [lsn_diff(primary_lsn, replay_lsn), 0].max
    previous_replay_lsn = session[:replica_lag_previous_replay_lsn]
    session[:replica_lag_previous_replay_lsn] = replay_lsn
    made_progress = previous_replay_lsn.nil? || lsn_diff(replay_lsn, previous_replay_lsn) > 0
    byte_breach = byte_lag > REPLICA_LAG_HARD_THRESHOLD_BYTES || (byte_lag > REPLICA_LAG_SOFT_THRESHOLD_BYTES && !made_progress)

    # An idle primary can leave a small WAL tail while its last transaction ages.
    # Ignore up to one WAL page when interpreting that age as replication lag.
    time_lag = (byte_lag > REPLICA_LAG_TIME_THRESHOLD_BYTES && !replay_age.to_s.empty?) ? Integer(replay_age) : 0
    time_breach = time_lag > REPLICA_LAG_THRESHOLD_SECONDS

    if byte_breach || time_breach
      session[:replica_lag_breach_count] = (session[:replica_lag_breach_count] || 0) + 1
      if session[:replica_lag_breach_count] >= 5
        Prog::PageNexus.assemble("#{ubid} replica lag high", ["PGReplicaLagHigh", id], ubid, resource_id: id, severity: "warning", extra_data: {byte_lag:, time_lag:, read_replica: read_replica?})
        session.delete(:replica_lag_page_checked)
      end
    elsif byte_lag < REPLICA_LAG_SOFT_THRESHOLD_BYTES * 0.1 && time_lag < REPLICA_LAG_THRESHOLD_SECONDS * 0.1
      session[:replica_lag_breach_count] = 0
      Page.from_tag_parts("PGReplicaLagHigh", id)&.incr_resolve
    end
  rescue => ex
    Clog.emit("Failed to observe replica lag", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
  end

  private def resolve_replica_lag(session)
    session[:replica_lag_breach_count] = 0
    session.delete(:replica_lag_previous_replay_lsn)
    return if session[:replica_lag_page_checked]
    session[:replica_lag_page_checked] = true
    Page.from_tag_parts("PGReplicaLagHigh", id)&.incr_resolve
  end

  REPLICA_LAG_SOFT_THRESHOLD_BYTES = 1024 * 1024 * 1024
  REPLICA_LAG_HARD_THRESHOLD_BYTES = 10 * 1024 * 1024 * 1024
  REPLICA_LAG_TIME_THRESHOLD_BYTES = 8 * 1024
  REPLICA_LAG_THRESHOLD_SECONDS = 15 * 60
  FAILOVER_LABELS = ["prepare_for_unplanned_take_over", "prepare_for_planned_take_over", "wait_fencing_of_old_primary", "verify_planned_take_over", "prepare_taking_over", "taking_over", "cancel_ongoing_backup", "backfill_wal_archive", "lockout", "wait_lockout_attempt", "wait_representative_lockout", "verify_take_over", "return_to_recovery"].freeze
  TAKE_OVER_COMMITTED_LABELS = ["return_to_recovery", "prepare_taking_over", "taking_over", "lockout", "wait_lockout_attempt"].freeze
  CATCH_UP_LABELS = ["wait_catch_up", "wait_synchronization"].freeze
  FENCE_LABELS = ["fence", "wait_fence_stop", "wait_in_fence", "wait_locked_out"].freeze
  MIN_ARCHIVAL_RATE_BYTES_PER_SEC = 10 * 1024 * 1024
  DISK_THROUGHPUT_BASELINE_MBPS = {
    "hetzner" => 128,
    "aws" => 448,
    "gcp" => 448,
    "leaseweb" => 100,
  }.freeze
end

# Table: postgres_server
# Columns:
#  id                      | uuid                     | PRIMARY KEY
#  created_at              | timestamp with time zone | NOT NULL DEFAULT now()
#  resource_id             | uuid                     | NOT NULL
#  vm_id                   | uuid                     |
#  timeline_id             | uuid                     | NOT NULL
#  timeline_access         | timeline_access          | NOT NULL DEFAULT 'push'::timeline_access
#  synchronization_status  | synchronization_status   | NOT NULL DEFAULT 'ready'::synchronization_status
#  version                 | text                     | NOT NULL
#  is_representative       | boolean                  | NOT NULL DEFAULT false
#  physical_slot_ready_id  | uuid                     |
#  image_family            | text                     | NOT NULL DEFAULT 'ubuntu-2204'::text
#  synchronous_standby_ids | uuid[]                   |
#  fenced_standby_lsns     | jsonb                    |
# Indexes:
#  postgres_server_pkey1                             | PRIMARY KEY btree (id)
#  postgres_server_resource_id_is_representative_idx | UNIQUE btree (resource_id) WHERE is_representative IS TRUE
#  postgres_server_resource_id_index                 | btree (resource_id)
# Check constraints:
#  image_family_check | (image_family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
#  version_check      | (version = ANY (ARRAY['16'::text, '17'::text, '18'::text, '19'::text]))
# Foreign key constraints:
#  postgres_server_timeline_id_fkey | (timeline_id) REFERENCES postgres_timeline(id)
#  postgres_server_vm_id_fkey       | (vm_id) REFERENCES vm(id)

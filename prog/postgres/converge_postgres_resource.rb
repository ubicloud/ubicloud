# frozen_string_literal: true

class Prog::Postgres::ConvergePostgresResource < Prog::Base
  subject_is :postgres_resource
  semaphore :retry_upgrade
  frame_accessor :total_disk_usage, :total_lsn, :servers_to_destroy, :upgrade_error, :upgrade_error_details, :upgrade_retryable, :reindex_jobs, :reindex_ready, :reindex_step, :unreachable_since

  label def start
    nap 60 if postgres_resource.read_replica? && !postgres_resource.parent.ready_for_read_replica?

    # Only the primary is checked here. A standby may be unreachable and
    # waiting for this convergence to replace it.
    check_invalidated_logical_slots([postgres_resource.representative_server]) if upgrading?

    timeline = postgres_resource.effective_timeline
    nap 60 if timeline.take_backup_for_converge_set?

    if timeline.latest_backup_size_in_gib.nil? || postgres_resource.latest_backup_too_large_for_target? ||
        postgres_resource.wal_since_latest_backup_too_large?
      timeline.incr_take_backup_for_converge
      register_deadline("wait_for_maintenance_window", 6 * 60 * 60, message: "finish taking backup for converge")
      nap 60
    end

    register_deadline("wait_for_maintenance_window", 10 * 60, message: "finish provisioning servers")

    hop_provision_servers
  end

  label def provision_servers
    hop_wait_servers_to_be_ready if postgres_resource.has_enough_fresh_servers?

    if postgres_resource.servers.all? { it.vm.vm_host } || !postgres_resource.location.metal?
      postgres_resource.provision_new_standby
    end

    nap 5
  end

  label def wait_servers_to_be_ready
    hop_provision_servers unless postgres_resource.has_enough_fresh_servers?
    hop_wait_for_maintenance_window if postgres_resource.has_enough_ready_servers?

    nap 0 if replace_lost_servers

    waiting_servers = postgres_resource.servers(eager: [:semaphores, vm: [:vm_storage_volumes, :sshable]]).reject { it.is_representative || it.needs_recycling? }
    total_disk_usage = waiting_servers.sum(&:data_disk_usage)

    total_lsn = waiting_servers.sum { |s| s.last_known_lsn ? s.lsn2int(s.last_known_lsn) : 0 }

    previous_total_disk_usage = self.total_disk_usage || 0
    previous_total_lsn = self.total_lsn || 0
    if total_disk_usage > previous_total_disk_usage || total_lsn > previous_total_lsn
      self.total_disk_usage = [total_disk_usage, previous_total_disk_usage].max
      self.total_lsn = [total_lsn, previous_total_lsn].max
      register_deadline("wait_for_maintenance_window", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish preparing servers")
    end

    nap 60
  end

  LOST_SERVER_PATIENCE = 5 * 60

  def replace_lost_servers
    building = postgres_resource.servers.select { it.being_built? && it.vm.provisioned_at && !it.recycle_unavailable_server_set? }
    self.unreachable_since = building.reject { reachable?(it) }.to_h { [it.id, unreachable_since.to_h[it.id] || Time.now.to_i] }

    lost = building.select { (since = unreachable_since[it.id]) && Time.now.to_i - since >= LOST_SERVER_PATIENCE }
    lost.each do |server|
      Clog.emit("Replacing a Postgres server that was lost while it was being built", {lost_postgres_server: {resource_ubid: postgres_resource.ubid, server_ubid: server.ubid, label: server.strand.label}})
      server.incr_recycle_unavailable_server
    end
    lost.any?
  end

  def reachable?(server)
    server.vm.sshable.available?
  rescue Sshable::SshError
    false
  end

  label def wait_for_maintenance_window
    hop_provision_servers unless postgres_resource.has_enough_fresh_servers?

    if postgres_resource.family_migration_in_progress? && !reindex_ready
      register_deadline("wait_for_maintenance_window", 24 * 60 * 60, message: "get a reindex decision for the image family migration")
      hop_wait_reindex_decision
    end

    window_applies = !postgres_resource.project.get_ff_postgres_maintenance_window_platform_only || postgres_resource.pending_platform_maintenance?
    if window_applies && !postgres_resource.in_maintenance_window? && !postgres_resource.bypass_maintenance_window_set?
      ignore_window = begin
        postgres_resource.representative_server.disk_usage_percent >= 95
      rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
        Clog.emit("Maintenance failed to check disk usage", Util.exception_to_hash(e, into: {resource_id: postgres_resource.id}))
        nap 60
      end
      nap 10 * 60 unless ignore_window
    end

    # Read replicas skip the in-place upgrade process and directly
    # recycle servers, which are provisioned at the target version instead of
    # the current version.
    if upgrading?
      # Verify logical failover slots are synced to the upgrade candidate before
      # fencing. Once the primary is stopped we can no longer query its slot
      # list, so failover_target's planned-mode sync check becomes a no-op.
      primary = postgres_resource.representative_server
      nap 30 unless primary.ready_for_planned_failover?
      # A configure or restart that is under way would start Postgres during the upgrade.
      nap 5 unless upgrade_candidate.ready_for_planned_failover?
      missing = primary.unsynced_logical_failover_slots(upgrade_candidate)
      # Slots can become invalid after the upgrade request, including copies
      # retained on the standby. Reject them before stopping the primary.
      check_invalidated_logical_slots([primary, upgrade_candidate])
      unless missing.empty?
        Clog.emit("Upgrade waiting for logical slot sync", {resource_id: postgres_resource.id, missing_slots: missing})
        nap 30
      end
      unless primary.follows_closely?(upgrade_candidate)
        Clog.emit("Upgrade waiting for a streaming candidate", {resource_id: postgres_resource.id, candidate: upgrade_candidate.ubid})
        nap 30
      end
      primary.incr_fence
      register_deadline("upgrade_standby", 10 * 60, message: "fence the primary for the upgrade")
      hop_wait_fence_primary
    end

    hop_recycle_representative_server
  end

  label def wait_fence_primary
    primary = postgres_resource.representative_server
    fence_requested = primary.fence_set?(cached: false)
    reason = "#{primary.ubid} was not fenced in time"

    if primary.strand.label == "wait_in_fence"
      complete, reason = upgrade_candidate.received_all_wal?(primary)
      hop_upgrade_standby if complete && upgrade_candidate.strand.label == "wait"
      reason ||= "#{upgrade_candidate.ubid} was busy"
      abort_upgrade_fence(primary, reason) if complete == false
    end

    abort_upgrade_fence(primary, reason) if deadline_at && Time.now > Time.new(deadline_at.to_s)

    unless fence_requested || primary.fenced_or_locked_out? || primary.strand.label == "unavailable" || postgres_resource.ongoing_failover?
      unregister_deadline("upgrade_standby")
      hop_wait_for_maintenance_window
    end

    nap 5
  end

  def abort_upgrade_fence(primary, reason)
    Clog.emit("Postgres upgrade aborted before it started", {postgres_upgrade_aborted: {resource_ubid: postgres_resource.ubid, primary_ubid: primary.ubid, candidate_ubid: upgrade_candidate.ubid, reason:}})
    postgres_resource.page_planned_failover_aborted(reason)
    primary.incr_unfence
    unregister_deadline("upgrade_standby")
    hop_wait_for_maintenance_window
  end

  label def upgrade_standby
    case upgrade_candidate.vm.sshable.d_check("upgrade_postgres")
    when "Succeeded"
      upgrade_candidate.vm.sshable.d_clean("upgrade_postgres")
      hop_update_metadata
    when "Failed"
      fail_upgrade("Database upgrade failed. We have reverted the database to the previous version, and it is now available again.")
    when "NotStarted"
      upgrade_candidate.timeline.cancel_ongoing_backup
      upgrade_candidate.vm.sshable.d_run("upgrade_postgres", "sudo", "postgres/bin/upgrade", postgres_resource.target_version, stdin: JSON.generate(upgrade_candidate.configure_hash))
    end

    nap 5
  end

  label def update_metadata
    upgrade_candidate.update(version: postgres_resource.target_version)
    upgrade_candidate.switch_to_new_timeline(parent_id: nil)
    upgrade_candidate.incr_configure
    upgrade_candidate.incr_restart

    hop_wait_upgrade_candidate
  end

  label def wait_reindex_decision
    hop_wait_for_maintenance_window unless postgres_resource.has_enough_fresh_servers?
    nap 60 unless reindex_jobs

    reindex_candidate.incr_install_rhizome if reindex_lockout?
    hop_wait_reindex_candidate
  end

  label def wait_reindex_candidate
    hop_wait_for_maintenance_window unless postgres_resource.has_enough_fresh_servers?
    nap 5 if reindex_candidate.install_rhizome_set? || reindex_candidate.strand.label != "wait"

    self.reindex_ready = true
    hop_wait_for_maintenance_window
  end

  label def wait_upgrade_candidate
    nap 5 if upgrade_candidate.restart_set? || upgrade_candidate.strand.label != "wait"

    hop_recycle_representative_server
  end

  label def upgrade_failed
    when_retry_upgrade_set? do
      nap 5 if upgrade_retryable && !postgres_resource.ready_for_upgrade_retry?
      decr_retry_upgrade
      if upgrade_retryable
        delete_from_stack("upgrade_error", "upgrade_error_details", "upgrade_retryable", "deadline_notified")
        unregister_deadline(deadline_target)
        Page.from_tag_parts("PostgresUpgradeFailed", postgres_resource.id)&.incr_resolve
        hop_start
      end
    end

    if postgres_resource.representative_server.strand.label == "wait_in_fence" && !postgres_resource.representative_server.unfence_set?
      logs = upgrade_candidate.vm.sshable.cmd("sudo journalctl -u upgrade_postgres")
      logs.split("\n").each { |line| Clog.emit("Postgres resource upgrade failed", {resource_id: postgres_resource.id, log: line}) }

      upgrade_candidate.update(synchronization_status: "catching_up")
      upgrade_candidate.incr_upgrade_failed
      postgres_resource.representative_server.incr_unfence
    end

    nap 6 * 60 * 60
  end

  label def recycle_representative_server
    unless postgres_resource.ongoing_failover?
      unless postgres_resource.representative_server.needs_recycling?
        hop_start_reindex if reindex_jobs
        hop_prune_servers
      end
      hop_prune_servers if postgres_resource.storage_auto_scale_canceled_set?
      # The old primary stays fenced after an upgrade, so the only way is on.
      if upgraded_candidate_busy?
        register_deadline("prune_servers", 10 * 60, message: "finish failing over representative server")
        nap 5
      end
      hop_provision_servers unless postgres_resource.has_enough_ready_servers?

      # Acquire advisory lock to prevent race with cancel_storage_auto_scale
      nap 5 unless DB.get(Sequel.function(:pg_try_advisory_xact_lock, postgres_resource.storage_auto_scale_lock_key))
      postgres_resource.incr_storage_auto_scale_not_cancellable unless postgres_resource.storage_auto_scale_not_cancellable_set?

      register_deadline(reindex_jobs ? "start_reindex" : "prune_servers", 10 * 60, message: "finish failing over representative server")
      postgres_resource.representative_server.trigger_failover(mode: "planned", switch_timeline: postgres_resource.family_migration_in_progress?, lockout: reindex_lockout?)
    end

    nap(reindex_lockout? ? 5 : 60)
  end

  label def start_reindex
    register_deadline("prune_servers", reindex_jobs.size * 15 * 60, message: "finish rebuilding indexes")
    hop_reindex
  end

  label def prune_servers
    postgres_resource.decr_storage_auto_scale_not_cancellable
    postgres_resource.decr_bypass_maintenance_window

    # Below we only keep servers that does not need recycling or are of the
    # current version. If there are more such servers than required, we prefer
    # ready and recent servers (in that order)
    servers_to_keep = postgres_resource.servers
      .reject { it.is_representative || it.needs_recycling? || it.version != postgres_resource.target_version }
      .sort_by { [(it.strand.label == "wait") ? 0 : 1, it.fallback_active? ? 1 : 0, -Option.postgres_family_rank(it.vm.family), Time.now - it.created_at] }
      .take(postgres_resource.target_standby_count) + [postgres_resource.representative_server]
    servers_to_destroy = (postgres_resource.servers - servers_to_keep).reject(&:retired_set?)
    servers_to_destroy.each(&:incr_destroy)
    self.servers_to_destroy = servers_to_destroy.map(&:id)

    servers_to_keep.each(&:incr_configure)
    postgres_resource.incr_update_billing_records

    hop_wait_prune_servers
  end

  label def wait_prune_servers
    nap 30 unless PostgresServer.where(id: servers_to_destroy).empty?

    pop "postgres resource is converged"
  end

  label def reindex
    primary = postgres_resource.representative_server
    nap 5 unless primary.strand.label == "wait"

    step = reindex_step.to_i
    database, sqls = reindex_jobs.to_a[step]
    unless database
      hop_prune_servers unless primary.hold_lockout_set?
      primary.decr_hold_lockout
      primary.incr_configure
      hop_wait_lockout_release
    end

    sshable = primary.vm.sshable
    unit = "reindex_#{strand.ubid}_#{step}"
    case sshable.d_check(unit)
    when "Succeeded"
      sshable.d_clean(unit)
      Page.from_tag_parts("PostgresReindexFailed", postgres_resource.id)&.incr_resolve
      self.reindex_step = step + 1
      nap 0
    when "Failed"
      Clog.emit("Postgres reindex failed", {postgres_reindex_failed: {ubid: postgres_resource.ubid, unit:, log: sshable.d_logs(unit, lines: 20).lines.map(&:chomp)}})
      locked_out = primary.hold_lockout_set?
      Prog::PageNexus.assemble("#{postgres_resource.ubid} reindex failed#{", primary locked out" if locked_out}", ["PostgresReindexFailed", postgres_resource.id], postgres_resource.ubid,
        resource_id: postgres_resource.id, severity: locked_out ? "critical" : "error")
      nap 60
    when "NotStarted"
      sshable.d_run(unit, "sudo", "-u", "postgres", "psql", "-U", "postgres", "-X", "-q",
        "-d", PostgresServer.conninfo(database), "-v", "ON_ERROR_STOP=1", stdin: sqls.map { "#{it.strip.delete_suffix(";")};\n" }.join)
    end

    nap 5
  end

  label def wait_lockout_release
    primary = postgres_resource.representative_server
    nap 5 if primary.configure_set? || primary.strand.label != "wait"

    hop_prune_servers
  end

  def reindex_lockout?
    reindex_jobs.to_h.values.flatten.any? { it != Prog::Postgres::ScanResourceCtype::REFRESH_VERSIONS_SQL }
  end

  def reindex_candidate
    @reindex_candidate ||= (postgres_resource.version.to_i < postgres_resource.target_version.to_i) ? upgrade_candidate : postgres_resource.family_migration_candidate
  end

  def upgrade_candidate
    @upgrade_candidate ||= postgres_resource.upgrade_candidate_server
  end

  def upgraded_candidate_busy?
    upgrading? && upgrade_candidate&.version == postgres_resource.target_version && upgrade_candidate.strand.label != "wait"
  end

  # Read replicas skip the in-place upgrade, so they are never upgrading here.
  def upgrading?
    !postgres_resource.read_replica? && postgres_resource.version != postgres_resource.target_version
  end

  def check_invalidated_logical_slots(servers)
    invalid_slots = servers.to_h { |server| [server.ubid, server.invalidated_logical_slots] }.reject { |_, slots| slots.empty? }
    return if invalid_slots.empty?

    Clog.emit("Postgres upgrade blocked by invalidated logical replication slots", {resource_id: postgres_resource.id, invalid_slots:})
    fail_upgrade("Upgrade blocked by invalidated logical replication slots. Your database remains online at PostgreSQL #{postgres_resource.version}.",
      details: invalid_slots.values.flat_map { |slots| slots.map { |name, reason| {"Slot" => name, "Reason" => reason} } }.uniq, retryable: true)
  end

  def fail_upgrade(message, details: [], retryable: false)
    self.upgrade_error = message
    self.upgrade_error_details = details
    self.upgrade_retryable = retryable
    Prog::PageNexus.assemble("#{postgres_resource.ubid} upgrade failed", ["PostgresUpgradeFailed", postgres_resource.id], postgres_resource.ubid,
      resource_id: postgres_resource.id, extra_data: {upgrade_error: message, upgrade_error_details: details})
    hop_upgrade_failed
  end
end

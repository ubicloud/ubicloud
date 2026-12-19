# frozen_string_literal: true

class Prog::Postgres::ConvergePostgresResource < Prog::Base
  subject_is :postgres_resource
  semaphore :retry_upgrade, :cancel_upgrade
  frame_accessor :total_disk_usage, :total_lsn, :servers_to_destroy, :upgrade_error, :upgrade_error_details, :upgrade_retryable, :reindex_jobs, :reindex_ready, :reindex_step, :upgrade_rhizome_installed, :upgrade_failed_at, :upgrade_candidate_id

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

  label def wait_for_maintenance_window
    hop_provision_servers unless postgres_resource.has_enough_fresh_servers?

    if postgres_resource.family_migration_in_progress? && !reindex_ready
      register_deadline("wait_for_maintenance_window", 24 * 60 * 60, message: "get a reindex decision for the image family migration")
      hop_wait_reindex_decision
    end

    if upgrading? && !upgrade_rhizome_installed
      upgrade_candidate.incr_install_rhizome
      hop_wait_upgrade_candidate_rhizome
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
      missing = postgres_resource.representative_server.unsynced_logical_failover_slots(upgrade_candidate)
      # Slots can become invalid after the upgrade request, including copies
      # retained on the standby. Reject them before stopping the primary.
      check_invalidated_logical_slots([postgres_resource.representative_server, upgrade_candidate])
      unless missing.empty?
        Clog.emit("Upgrade waiting for logical slot sync", {resource_id: postgres_resource.id, missing_slots: missing})
        nap 30
      end
      postgres_resource.representative_server.incr_fence
      hop_wait_fence_primary
    end

    hop_recycle_representative_server
  end

  label def wait_fence_primary
    hop_upgrade_standby if postgres_resource.representative_server.strand.label == "wait_in_fence"

    nap 5
  end

  label def upgrade_standby
    case upgrade_candidate.vm.sshable.d_check("upgrade_postgres")
    when "Succeeded"
      upgrade_candidate.vm.sshable.d_clean("upgrade_postgres")
      hop_update_metadata
    when "Failed"
      message, details = upgrade_failure_report
      fail_upgrade(message, details:)
    when "NotStarted"
      upgrade_candidate.timeline.cancel_ongoing_backup
      self.upgrade_candidate_id = upgrade_candidate.id
      upgrade_candidate.vm.sshable.d_run("upgrade_postgres", "sudo", "postgres/bin/upgrade", postgres_resource.target_version, postgres_resource.version, stdin: JSON.generate(upgrade_candidate.configure_hash))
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

  # The candidate can be a standby bootstrapped with an older rhizome, so
  # install the current one, which takes the source version, before fencing.
  label def wait_upgrade_candidate_rhizome
    hop_provision_servers unless postgres_resource.has_enough_fresh_servers?
    nap 5 if upgrade_candidate.install_rhizome_set? || upgrade_candidate.strand.label != "wait"

    self.upgrade_rhizome_installed = true
    hop_wait_for_maintenance_window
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
        delete_from_stack("upgrade_error", "upgrade_error_details", "upgrade_retryable", "upgrade_failed_at", "deadline_notified")
        unregister_deadline(deadline_target)
        Page.from_tag_parts("PostgresUpgradeFailed", postgres_resource.id)&.incr_resolve
        hop_start
      end
    end

    if postgres_resource.representative_server.strand.label == "wait_in_fence" && !postgres_resource.representative_server.unfence_set?
      logs = upgrade_candidate.vm.sshable.cmd("sudo journalctl -u upgrade_postgres")
      logs.split("\n").each { |line| Clog.emit("Postgres resource upgrade failed", {resource_id: postgres_resource.id, log: line}) }

      postgres_resource.representative_server.incr_unfence
    end

    when_cancel_upgrade_set? do
      hop_wait_cancel_upgrade
    end

    nap 6 * 60 * 60
  end

  label def wait_cancel_upgrade
    nap 5 if postgres_resource.representative_server.strand.label == "wait_in_fence"
    hop_cancel_upgrade
  end

  # Only a candidate that pg_upgrade ran on is destroyed: it promoted itself
  # and cannot rejoin as a standby. A failure before that leaves a healthy
  # standby. The recorded id, not a new lookup, finds the candidate, so a
  # candidate that is already gone does not stand in for another standby.
  label def cancel_upgrade
    decr_cancel_upgrade
    register_deadline(nil, 10 * 60, message: "destroy the server of the canceled upgrade")
    candidate = upgrade_candidate_id && PostgresServer[upgrade_candidate_id]
    candidate&.incr_destroy
    self.servers_to_destroy = Array(candidate&.id)

    postgres_resource.update(target_version: postgres_resource.version)
    postgres_resource.read_replicas_dataset.update(target_version: postgres_resource.version)
    Page.from_tag_parts("PostgresUpgradeFailed", postgres_resource.id)&.incr_resolve

    hop_wait_prune_servers
  end

  label def recycle_representative_server
    unless postgres_resource.ongoing_failover?
      unless postgres_resource.representative_server.needs_recycling?
        hop_start_reindex if reindex_jobs
        hop_prune_servers
      end
      hop_prune_servers if postgres_resource.storage_auto_scale_canceled_set?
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
    servers_to_destroy = (postgres_resource.servers - servers_to_keep)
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

  UPGRADE_REVERTED_MESSAGE = "We have reverted the database to the previous version, and it is now available again."

  # Rhizome writes the report on failure, but not when bin/upgrade fails before
  # it starts the upgrade or when writing the report fails. The primary is
  # fenced here, so use a generic message for a missing or malformed report
  # rather than fail the label.
  def upgrade_failure_report
    report = begin
      JSON.parse(upgrade_candidate.vm.sshable.cmd("sudo cat /dat/upgrade/:version/failure.json", version: postgres_resource.target_version))
    rescue Sshable::SshError, JSON::ParserError
      nil
    end
    details = report["details"] if report.is_a?(Hash)
    if details.is_a?(Array) && details.all?(Hash)
      ["Database upgrade failed at the step \"#{report["step"]}\". #{UPGRADE_REVERTED_MESSAGE}", details]
    else
      ["Database upgrade failed. #{UPGRADE_REVERTED_MESSAGE}", []]
    end
  end

  def fail_upgrade(message, details: [], retryable: false)
    self.upgrade_error = message
    self.upgrade_error_details = details
    self.upgrade_retryable = retryable
    self.upgrade_failed_at = time_string(Time.now)
    Prog::PageNexus.assemble("#{postgres_resource.ubid} upgrade failed", ["PostgresUpgradeFailed", postgres_resource.id], postgres_resource.ubid,
      resource_id: postgres_resource.id, extra_data: {upgrade_error: message, upgrade_error_details: details})
    hop_upgrade_failed
  end
end

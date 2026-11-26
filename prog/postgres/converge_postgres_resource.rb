# frozen_string_literal: true

class Prog::Postgres::ConvergePostgresResource < Prog::Base
  subject_is :postgres_resource
  semaphore :cancel_upgrade
  frame_accessor :total_disk_usage, :total_lsn, :servers_to_destroy, :upgrade_error, :upgrade_error_details, :upgrade_retryable, :upgrade_failed_at

  label def start
    nap 60 if postgres_resource.read_replica? && !postgres_resource.parent.ready_for_read_replica?

    timeline = postgres_resource.effective_timeline
    nap 60 if timeline.take_backup_for_converge_set?

    if timeline.latest_backup_size_in_gib.nil? || postgres_resource.latest_backup_too_large_for_target?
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
    if postgres_resource.version != postgres_resource.target_version && !postgres_resource.read_replica?
      # Verify logical failover slots are synced to the upgrade candidate before
      # fencing. Once the primary is stopped we can no longer query its slot
      # list, so failover_target's planned-mode sync check becomes a no-op.
      missing = postgres_resource.representative_server.unsynced_logical_failover_slots(upgrade_candidate)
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
      args = [postgres_resource.target_version]
      # Pass the source version only when skipping versions, so a candidate
      # with older rhizome that takes a single argument can still upgrade.
      args << postgres_resource.version if postgres_resource.target_version.to_i - postgres_resource.version.to_i > 1
      upgrade_candidate.vm.sshable.d_run("upgrade_postgres", "sudo", "postgres/bin/upgrade", *args, stdin: JSON.generate(upgrade_candidate.configure_hash))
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

  label def wait_upgrade_candidate
    nap 5 if upgrade_candidate.restart_set? || upgrade_candidate.strand.label != "wait"

    hop_recycle_representative_server
  end

  label def upgrade_failed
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

  # The candidate promoted itself during the failed upgrade, so it cannot
  # rejoin as a standby. Destroy it and go back to the current version. An
  # operator may have destroyed the candidate already.
  label def cancel_upgrade
    decr_cancel_upgrade
    register_deadline(nil, 10 * 60, message: "destroy the server of the canceled upgrade")
    candidate = upgrade_candidate
    candidate&.incr_destroy
    self.servers_to_destroy = Array(candidate&.id)

    postgres_resource.update(target_version: postgres_resource.version)
    postgres_resource.read_replicas_dataset.update(target_version: postgres_resource.version)
    Page.from_tag_parts("PostgresUpgradeFailed", postgres_resource.id)&.incr_resolve

    hop_wait_prune_servers
  end

  label def recycle_representative_server
    unless postgres_resource.ongoing_failover?
      hop_prune_servers unless postgres_resource.representative_server.needs_recycling?
      hop_prune_servers if postgres_resource.storage_auto_scale_canceled_set?
      hop_provision_servers unless postgres_resource.has_enough_ready_servers?

      # Acquire advisory lock to prevent race with cancel_storage_auto_scale
      nap 5 unless DB.get(Sequel.function(:pg_try_advisory_xact_lock, postgres_resource.storage_auto_scale_lock_key))
      postgres_resource.incr_storage_auto_scale_not_cancellable unless postgres_resource.storage_auto_scale_not_cancellable_set?

      register_deadline(nil, 10 * 60, message: "finish failing over representative server")
      postgres_resource.representative_server.trigger_failover(mode: "planned", switch_timeline: postgres_resource.family_migration_in_progress?)
    end

    nap 60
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

  def upgrade_candidate
    @upgrade_candidate ||= postgres_resource.upgrade_candidate_server
  end

  UPGRADE_REVERTED_MESSAGE = "We have reverted the database to the previous version, and it is now available again."

  # Rhizome writes the report on failure. Older rhizome does not, and a
  # failure can also happen before the report is written.
  def upgrade_failure_report
    report = JSON.parse(upgrade_candidate.vm.sshable.cmd("sudo cat /dat/upgrade/:version/failure.json", version: postgres_resource.target_version))
    ["Database upgrade failed at the step \"#{report["step"]}\". #{UPGRADE_REVERTED_MESSAGE}", report["details"]]
  rescue Sshable::SshError, JSON::ParserError
    ["Database upgrade failed. #{UPGRADE_REVERTED_MESSAGE}", []]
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

# frozen_string_literal: true

class Prog::Postgres::PostgresTimelineNexus < Prog::Base
  subject_is :postgres_timeline

  BACKUP_CPU_WEIGHT = 25
  BACKUP_DEADLINE_SECONDS = 6 * 60 * 60
  BACKUP_DURATION_SECONDS_PER_GIB = 30

  def self.assemble(location_id:, parent_id: nil, backup_schedule: nil, backup_from_standby: false)
    if parent_id && (parent = PostgresTimeline[parent_id]).nil?
      fail "No existing parent"
    end

    unless (location = Location[location_id])
      fail "No existing location"
    end

    DB.transaction do
      postgres_timeline = PostgresTimeline.create(parent_id:, location_id: location.id, backup_from_standby:, **(backup_schedule || parent&.backup_schedule || {}))
      if postgres_timeline.generate_blob_storage_credentials?
        postgres_timeline.update(access_key: SecureRandom.hex(16), secret_key: SecureRandom.hex(32))
      end
      Strand.create_with_id(postgres_timeline, prog: "Postgres::PostgresTimelineNexus", label: "start")
    end
  end

  def before_run
    super

    return if postgres_timeline.created_at > Time.now - 6 * 60 * 60

    latest_backup_completed_at = postgres_timeline.backups.map(&:last_modified).max
    missing_backup_after = if latest_backup_completed_at
      (postgres_timeline.backup_period_hours + 24) * 60 * 60
    else
      BACKUP_DEADLINE_SECONDS
    end
    missing_backup_since = latest_backup_completed_at || postgres_timeline.created_at
    missing_backup = postgres_timeline.leader && missing_backup_since < Time.now - missing_backup_after
    backup_duration = backup_duration_seconds if missing_backup
    if missing_backup && missing_backup_since < Time.now - missing_backup_after - backup_duration
      severity = (latest_backup_completed_at && latest_backup_completed_at < Time.now - missing_backup_after - 24 * 60 * 60 - backup_duration) ? "error" : "warning"
      Prog::PageNexus.assemble("Missing backup at #{postgres_timeline}!", ["MissingBackup", postgres_timeline.id], postgres_timeline.ubid, resource_id: postgres_timeline.id, severity:)
    else
      Page.from_tag_parts("MissingBackup", postgres_timeline.id)&.incr_resolve
    end
  end

  def backup_duration_seconds
    backup_size_gib = postgres_timeline.latest_backup_size_in_gib
    if backup_size_gib.nil? && (leader = postgres_timeline.leader)
      backup_size_gib = leader.data_disk_usage.fdiv(1024 * 1024).ceil
    end
    backup_size_gib.to_i * BACKUP_DURATION_SECONDS_PER_GIB
  end

  label def start
    if postgres_timeline.blob_storage
      postgres_timeline.setup_blob_storage
      hop_setup_bucket
    end

    hop_wait_leader
  end

  label def setup_bucket
    nap 1 if postgres_timeline.aws? && !Config.aws_postgres_iam_access && !aws_access_key_is_available?

    postgres_timeline.create_bucket
    postgres_timeline.set_lifecycle_policy
    hop_wait_leader
  end

  label def wait_leader
    hop_wait unless PostgresServer[timeline_id: postgres_timeline.id]

    leader = postgres_timeline.leader
    nap 5 if leader.nil? || leader.strand.label != "wait" || !leader.walg_credentials_ready?
    hop_wait
  end

  label def wait
    when_refresh_blob_storage_policy_set? do
      decr_refresh_blob_storage_policy
      postgres_timeline.refresh_blob_storage_policy
    end

    when_refresh_lifecycle_policy_set? do
      decr_refresh_lifecycle_policy
      postgres_timeline.set_lifecycle_policy if postgres_timeline.blob_storage
      postgres_timeline.update(cached_earliest_backup_at: nil)
    end

    dependent = PostgresServer[timeline_id: postgres_timeline.id]
    if dependent.nil? && postgres_timeline.backups.empty? && Time.now - postgres_timeline.created_at > 10 * 24 * 60 * 60
      Clog.emit("Self-destructing timeline as no leader or backups are present and it is older than 10 days", postgres_timeline)
      hop_destroy
    end

    hop_take_backup if postgres_timeline.need_backup?

    nap 20 * 60
  end

  label def take_backup
    hop_wait unless postgres_timeline.leader

    # A standby backup waits without a limit, e.g. for broken WAL archiving to
    # recover, so page instead of killing it. Retries do not extend the deadline.
    if postgres_timeline.backup_from_standby
      register_deadline("wait", BACKUP_DEADLINE_SECONDS, message: "finish postgres backup")
    end

    sshable = postgres_timeline.backup_server.vm.sshable
    case (state = sshable.d_check("take_postgres_backup"))
    when "Succeeded"
      # Update before d_clean, which cannot be rolled back.
      lsn = postgres_timeline.latest_completed_backup_lsn
      postgres_timeline.update(backup_inprogress_server_id: nil, **{latest_backup_lsn: lsn}.compact)
      sshable.d_clean("take_postgres_backup")
      decr_take_backup_for_converge
      hop_wait
    when "InProgress"
      nap 60
    else # "Failed", "NotStarted"
      # The retry may run on another server, which would leave this unit behind.
      sshable.d_clean("take_postgres_backup") if state == "Failed"
      nap 60 unless (source = postgres_timeline.backup_candidate_server)

      size_gib = source.data_disk_usage(raise_on_error: true).fdiv(1024 * 1024).ceil

      args = ["sudo", source.standby? ? "postgres/bin/take-backup-standby" : "postgres/bin/take-backup", source.version]
      args << ((source.image_family == "ubuntu-2204") ? BACKUP_CPU_WEIGHT.to_s : "idle") if postgres_timeline.walg_optimized_config_enabled?

      source.vm.sshable.d_run("take_postgres_backup", *args)
      postgres_timeline.update(latest_backup_started_at: Time.now, latest_backup_size_in_gib: size_gib, backup_inprogress_server_id: source.id)
      Clog.emit("Started postgres backup", [postgres_timeline, {backup_server: source.ubid, backup_from_standby: source.standby?}])
      nap 60
    end
  end

  label def destroy
    decr_destroy
    postgres_timeline.destroy_blob_storage if postgres_timeline.blob_storage
    # Resolve every page about the timeline so none orphans after it is gone.
    Page.incr_resolve(Page.active.for_resource(postgres_timeline.id).select(:id))
    postgres_timeline.destroy
    pop "postgres timeline is deleted"
  end

  def aws_access_key_is_available?
    iam_client.list_access_keys(user_name: postgres_timeline.ubid).access_key_metadata.any? { it.access_key_id == postgres_timeline.access_key }
  end

  def iam_client
    postgres_timeline.location.location_credential_aws.iam_client
  end
end

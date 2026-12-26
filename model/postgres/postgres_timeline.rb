# frozen_string_literal: true

require_relative "../../model"
require "aws-sdk-s3"

class PostgresTimeline < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :parent, class: self
  one_to_one :leader, class: :PostgresServer, key: :timeline_id, conditions: {timeline_access: "push"}, order: Sequel.desc(:is_representative), is_used: true
  many_to_one :backup_inprogress_server, class: :PostgresServer, read_only: true
  many_to_one :location, read_only: true

  plugin ResourceMethods, encrypted_columns: :secret_key
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :destroy, :take_backup_for_converge, :refresh_blob_storage_policy, :refresh_lifecycle_policy

  BACKUP_BUCKET_EXPIRATION_DAYS = 8
  SENTINEL_MAX_BYTES = 64 * 1024
  BACKUP_PERIOD_HOURS_OPTIONS = [6, 8, 12, 24, 48, 72, 168].freeze
  DOWNLOAD_CREDENTIALS_DURATION_SECONDS = 60 * 60 * 36
  RESTORE_MARGIN_SECONDS = 12 * 60 * 60
  WAL_ARCHIVE_TIMEOUT_SECONDS = 60
  WAL_ARCHIVE_MARGIN_SECONDS = 5
  WAL_ARCHIVE_LAG_TOLERANCE_SECONDS = 3 * 60
  BLOB_STORAGE_SETUP_LABELS = %w[start setup_bucket].freeze
  RECOVERABLE_LISTING_ERRORS = ["Access Key Id you provided does not exist in our records.", "The specified bucket does not exist", "AccessDenied", "No route to host", "Connection refused"].freeze

  def before_destroy
    super
    wal_archive_monitor_ds.delete
  end

  def bucket_name
    ubid
  end

  def walg_config_env_contents(server)
    return "" unless walg_optimized_config_enabled?
    return "" unless (params = walg_config_params(server))

    direct_io = walg_direct_io_enabled?
    direct_io_drive_count = server.storage_device_paths.count if direct_io
    WalgConfig.config_env_contents(**params, direct_io:, direct_io_drive_count:)
  end

  def walg_optimized_config_enabled?
    !leader.nil? && !leader.resource.project.get_ff_postgres_walg_optimized_config_disabled
  end

  def walg_direct_io_enabled?
    !leader.resource.project.get_ff_postgres_walg_direct_io_disabled
  end

  def need_backup?
    return false if blob_storage.nil?
    return false if leader.nil?
    return true if take_backup_for_converge_set?

    if backup_window_start_at.nil?
      return false if latest_backup_started_at && latest_backup_started_at > Time.now - 60 * 60 * backup_period_hours
    elsif !backup_due?
      return false
    end

    backup_server.vm.sshable.d_check("take_postgres_backup") != "InProgress"
  end

  def backup_server
    server = backup_inprogress_server
    (server.nil? || backup_server_gone?(server)) ? leader : server
  end

  # A server going away cannot report on its backup, and nothing else clears it
  # until its row is gone, which for a standby can take until converge replaces
  # it. Stop tracking it so the next backup starts elsewhere.
  def backup_server_gone?(server)
    server.destroy_set? || server.recycle_unavailable_server_set?
  end

  # nil while a failover or fence is under way, so the caller waits.
  def backup_candidate_server
    resource = leader.resource
    return leader unless backup_from_standby
    return if resource.ongoing_failover? || leader.fenced_or_locked_out?

    resource.servers(eager: [:semaphores, :strand]).select {
      it.standby? &&
        it.timeline_id == id &&
        it.synchronization_status == "ready" &&
        it.strand.label == "wait" &&
        !it.destroy_set? &&
        !it.recycle_set? &&
        !it.recycle_unavailable_server_set? &&
        !it.recycle_by_user_request_set? &&
        it.lsn_caught_up
    }.min_by { [it.needs_recycling? ? 1 : 0, -it.created_at.to_f] } || leader
  end

  def backup_slot_open_at
    current_hour = Time.now.to_i / 3600
    offset_hours = (current_hour - backup_window_start_at) % backup_period_hours
    Time.at((current_hour - offset_hours) * 3600)
  end

  def backup_due?
    latest_backup_started_at.nil? || latest_backup_started_at < backup_slot_open_at
  end

  def next_backup_slot_at
    return unless backup_window_start_at

    backup_due? ? backup_slot_open_at : backup_slot_open_at + 60 * 60 * backup_period_hours
  end

  def backup_period_hours_options(long_periods:)
    options = long_periods ? BACKUP_PERIOD_HOURS_OPTIONS : BACKUP_PERIOD_HOURS_OPTIONS.select { it <= 24 }
    (options | [backup_period_hours]).sort
  end

  def backup_schedule
    values.slice(:backup_window_start_at, :backup_retention_days, :backup_period_hours)
  end

  def validate
    super
    validates_includes(0..23, :backup_window_start_at, allow_nil: true, message: "must be between 0 and 23")
    validates_includes(1..35, :backup_retention_days, allow_nil: true, message: "must be between 1 and 35")
    validates_includes(BACKUP_PERIOD_HOURS_OPTIONS, :backup_period_hours, allow_nil: true, message: "must be one of #{BACKUP_PERIOD_HOURS_OPTIONS.join(", ")}")
  end

  # Best effort: must not block the failover or upgrade calling it. Only a
  # standby backup can hold up the server being promoted or upgraded, so
  # timelines backing up on the leader keep leaving theirs to fail.
  def cancel_ongoing_backup
    return unless (server = backup_inprogress_server)

    update(backup_inprogress_server_id: nil)
    return if !backup_from_standby || backup_server_gone?(server)

    server.vm.sshable.cmd("sudo postgres/bin/cancel-ongoing-backup")
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Could not stop the postgres backup", Util.exception_to_hash(ex, into: {ubid:}))
  end

  # wal-g segment names are `<timeline 8hex><log 8hex><seg 8hex>`; .history
  # & other objects don't match
  WAL_SEGMENT_RE = /\A[0-9A-F]{24}\z/

  # To allow overriding in specs
  def self.any_archived_wal?(timeline)
    timeline.any_archived_wal?
  end

  # Whether any WAL segment has been archived. Gates unarchive E2E until
  # post-backup writes land in the archive, not the live tail segment.
  def any_archived_wal?
    return false if blob_storage.nil?
    list_objects("wal_005/").any? { WAL_SEGMENT_RE.match?(it.key.delete_prefix("wal_005/").split(".").first) }
  end

  def backups
    return @backups if @backups
    return @backups = [] if blob_storage.nil?

    @backups = list_objects("basebackups_005/", delimiter: "/").select { it.key.end_with?("backup_stop_sentinel.json") }
  end

  def known_backups
    backups
  rescue => ex
    Clog.emit("Backup fetch exception", Util.exception_to_hash(ex, into: {ubid:}))
    raise unless RECOVERABLE_LISTING_ERRORS.any? { ex.message.include?(it) }

    nil
  end

  def setting_up_blob_storage?
    BLOB_STORAGE_SETUP_LABELS.include?(strand&.label)
  end

  # Propagate listing errors so replica setup can distinguish a failed
  # listing from a missing backup.
  def any_backup?
    list_objects("basebackups_005/", delimiter: "/").any? { it.key.end_with?("backup_stop_sentinel.json") }
  rescue => ex
    raise unless setting_up_blob_storage? && ex.message.include?("The specified bucket does not exist")

    false
  end

  # The sentinel sits in a bucket the customer can write to, so treat its size
  # and contents as untrusted. A failed read must not hold up the backup.
  def latest_completed_backup_lsn
    @backups = nil
    newest = backups.max_by(&:last_modified)
    return unless newest&.size&.between?(1, SENTINEL_MAX_BYTES)
    return unless (body = get_object(newest.key))
    return unless (start_lsn = JSON.parse(body)&.dig("LSN")).is_a?(Integer) && start_lsn.between?(0, 2**64 - 1)

    PostgresServer.int2lsn(start_lsn)
  rescue => ex
    Clog.emit("Could not read the wal-g backup sentinel", Util.exception_to_hash(ex, into: {ubid:}))
    nil
  end

  def latest_backup_label_before_target(target:)
    backup = backups.sort_by(&:last_modified).rfind { it.last_modified < target }
    fail "BUG: no backup found" unless backup

    backup.key.delete_prefix("basebackups_005/").delete_suffix("_backup_stop_sentinel.json")
  end

  # To allow overriding in specs
  def self.earliest_restore_time(timeline)
    timeline.earliest_restore_time
  end

  def backup_bucket_expiration_days
    backup_retention_days + (backup_period_hours / 24.0).ceil
  end

  def self_destruct_after_days
    [BACKUP_BUCKET_EXPIRATION_DAYS, backup_bucket_expiration_days].max + 2
  end

  def earliest_restore_time
    # Check if we have cached earliest backup time, if not, calculate it.
    # The cached time is valid if its within the bucket expiration days, less the restore margin.
    time_limit = Time.now - backup_bucket_expiration_days * 24 * 60 * 60 + RESTORE_MARGIN_SECONDS

    if cached_earliest_backup_at.nil? || cached_earliest_backup_at <= time_limit
      return unless (listed_backups = known_backups)

      earliest_backup = listed_backups
        .select { |b| b.last_modified > time_limit }
        .map(&:last_modified).min

      update(cached_earliest_backup_at: earliest_backup)
    end

    if cached_earliest_backup_at
      cached_earliest_backup_at + 5 * 60
    end
  end

  def latest_restore_time(archived_until = self.archived_until)
    archived_until ? archived_until - WAL_ARCHIVE_TIMEOUT_SECONDS - WAL_ARCHIVE_MARGIN_SECONDS : Time.now
  end

  def latest_accepted_restore_time(archived_until = self.archived_until)
    now = Time.now
    (archived_until && archived_until <= now - WAL_ARCHIVE_LAG_TOLERANCE_SECONDS) ? latest_restore_time(archived_until) : now
  end

  def archived_until
    wal_archive_monitor_ds.get(:archived_until)
  end

  def wal_archive_monitor_ds
    DB[:postgres_wal_archive_monitor].where(postgres_timeline_id: id)
  end

  def update_archived_until(archived_until)
    DB[:postgres_wal_archive_monitor]
      .insert_conflict(target: :postgres_timeline_id, update: {archived_until: Sequel.function(:greatest, Sequel[:postgres_wal_archive_monitor][:archived_until], Sequel[:excluded][:archived_until])})
      .insert(postgres_timeline_id: id, archived_until:)
  end

  def aws?
    location.aws?
  end

  def provider_dispatcher_group_name
    location.provider_dispatcher_group_name
  end

  S3BlobStorage = Struct.new(:url)

  def blob_storage_endpoint
    @blob_storage_endpoint ||= blob_storage.url || blob_storage.ip4_urls.sample
  end

  def blob_storage_policy
    {Version: "2012-10-17", Statement: [{Effect: "Allow", Action: ["s3:*"], Resource: ["arn:aws:s3:::#{ubid}*"]}]}
  end

  # Least-privilege, read-only policy handed to customers for downloading their own
  # backups. Passed as an inline STS session policy when minting temporary credentials
  # (see #create_download_credentials) rather than attached to a persistent IAM/canned
  # policy object, since no standing credential is created for this feature.
  def download_blob_storage_policy
    {Version: "2012-10-17", Statement: [
      {Effect: "Allow", Action: ["s3:ListBucket", "s3:GetBucketLocation"], Resource: ["arn:aws:s3:::#{ubid}"]},
      {Effect: "Allow", Action: ["s3:GetObject", "s3:GetObjectVersion"], Resource: ["arn:aws:s3:::#{ubid}/basebackups_005/*", "arn:aws:s3:::#{ubid}/wal_005/*"]},
    ]}
  end
end

# Table: postgres_timeline
# Columns:
#  id                          | uuid                     | PRIMARY KEY
#  created_at                  | timestamp with time zone | NOT NULL DEFAULT now()
#  parent_id                   | uuid                     |
#  access_key                  | text                     |
#  secret_key                  | text                     |
#  latest_backup_started_at    | timestamp with time zone |
#  location_id                 | uuid                     |
#  cached_earliest_backup_at   | timestamp with time zone |
#  backup_period_hours         | smallint                 | NOT NULL DEFAULT 24
#  latest_backup_size_in_gib   | bigint                   |
#  latest_backup_lsn           | pg_lsn                   |
#  backup_window_start_at      | smallint                 |
#  backup_retention_days       | smallint                 | NOT NULL DEFAULT 7
#  backup_inprogress_server_id | uuid                     |
#  backup_from_standby         | boolean                  | NOT NULL DEFAULT false
# Indexes:
#  postgres_timeline_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_timeline_location_id_fkey | (location_id) REFERENCES location(id)
# Referenced By:
#  postgres_server | postgres_server_timeline_id_fkey | (timeline_id) REFERENCES postgres_timeline(id)

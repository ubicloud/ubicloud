# frozen_string_literal: true

require_relative "../../model"

class PostgresResource < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :project
  one_to_many :active_billing_records, class: :BillingRecord, key: :resource_id, read_only: true, &:active
  many_to_one :parent, class: self
  one_to_many :servers, class: :PostgresServer, key: :resource_id, read_only: true
  one_to_one :representative_server, class: :PostgresServer, key: :resource_id, conditions: {is_representative: true}, read_only: true
  one_through_one :timeline, class: :PostgresTimeline, join_table: :postgres_server, left_key: :resource_id, conditions: {Sequel[:postgres_server][:is_representative] => true}, read_only: true
  one_to_many :metric_destinations, class: :PostgresMetricDestination, remover: nil, clearer: nil
  one_to_many :log_destinations, class: :PostgresLogDestination, remover: nil, clearer: nil
  many_to_one :private_subnet, read_only: true
  one_to_one :private_link_service, read_only: true
  many_to_one :location, read_only: true
  one_to_many :read_replicas, class: :PostgresResource, key: :parent_id, conditions: {restore_target: nil}, read_only: true
  one_to_one :init_script, class: :PostgresInitScript, key: :id, read_only: true

  plugin :association_dependencies, metric_destinations: :destroy, log_destinations: :destroy, init_script: :destroy
  dataset_module Pagination
  dataset_module do
    # Resources a private link service can still be created for or attached to.
    def without_private_link_service
      exclude(Sequel[:postgres_resource][:id] => PrivateLinkService.exclude(postgres_resource_id: nil).select(:postgres_resource_id))
    end
  end

  plugin ResourceMethods, redacted_columns: [:root_cert_1, :root_cert_2, :server_cert, :trusted_ca_certs, :client_root_cert_1, :client_root_cert_2, :client_cert],
    encrypted_columns: [:superuser_password, :root_cert_key_1, :root_cert_key_2, :server_cert_key, :client_root_cert_key_1, :client_root_cert_key_2, :client_cert_key, :parseable_password]
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :initial_provisioning, :refresh_dns_record, :update_billing_records,
    :destroy, :refresh_certificates, :use_different_az, :check_disk_usage,
    :storage_auto_scale_action_performed_80, :storage_auto_scale_action_performed_85, :storage_auto_scale_action_performed_90,
    :storage_auto_scale_canceled, :storage_auto_scale_not_cancellable, :skip_strict_memory_overcommit,
    :bypass_maintenance_window, :cert_renewed, :use_dual_nic, :use_single_nic, :destroy_without_archiving
  include ObjectTag::Cleanup

  ServerExclusionFilters = Struct.new(:exclude_host_ids, :exclude_data_centers, :exclude_availability_zones, :availability_zone, :availability_zone_required)

  def display_location
    location.display_name
  end

  # AWS management SSH uses IPv6 (so the mgmt NIC gets no IPv4 EIP) only when
  # the flag is on and the subnet has a dedicated mgmt security group with the
  # control plane SSH ingress rules.
  def aws_ssh_ipv6?
    return false unless location.aws? && project.get_ff_postgres_aws_ssh_ipv6
    private_subnet.dedicated_mgmt_security_group?
  end

  def any_server_has_management_nic?
    !Nic.where(is_management: true, vm_id: servers_dataset.select(:vm_id)).empty?
  end

  def path
    "/location/#{display_location}/postgres/#{name}"
  end

  # The private link service fronting this resource follows its primary.
  def reconcile_private_link_service
    Semaphore.incr(private_link_service_dataset.select(:id), "reconcile")
  end

  def vm_size
    representative_server.vm.display_size.gsub("burstable", "hobby")
  end

  def storage_size_gib
    representative_server.storage_size_gib
  end

  def version
    representative_server.version
  end

  RUNNING_STRAND_LABELS = %w[wait refresh_certificates refresh_dns_record].freeze
  UNAVAILABLE_STRAND_LABELS = %w[unavailable lockout wait_lockout_attempt wait_locked_out].freeze

  def display_state
    return "deleting" if destroying_set? || destroy_set? || strand.nil?

    server_strand_label = representative_server.strand.label
    return "unavailable" if UNAVAILABLE_STRAND_LABELS.include?(server_strand_label)
    return "restoring_backup" if server_strand_label == "initialize_database_from_backup"
    return "replaying_wal" if ["wait_catch_up", "wait_synchronization"].include?(server_strand_label)
    return "finalizing_restore" if server_strand_label == "wait_recovery_completion"
    return "restarting" if server_strand_label == "wait" && representative_server.restart_set?
    return "running" if RUNNING_STRAND_LABELS.include?(strand.label) && !initial_provisioning_set?

    "creating"
  end

  # Update prog assemble method when updating this
  def uses_publicly_signed_certificates?
    !!(hostname_version == "v3" &&
      Config.acme_email &&
      location.dns_suffix.to_s.empty? &&
      !project.get_ff_postgres_hostname_override &&
      dns_zone)
  end

  def hostname_suffix
    domain = (hostname_version == "v3") ? Config.postgres_service_hostname_v3 : Config.postgres_service_hostname
    project&.get_ff_postgres_hostname_override || [location.dns_suffix, domain].compact.join(".")
  end

  def dns_zone
    @dns_zone ||= DnsZone[project_id: Config.postgres_service_project_id, name: hostname_suffix]
  end

  def can_add_aaaa_record?
    !location.aws? &&
      dns_zone &&
      representative_server.vm.ip6_string &&
      dns_zone
        .records_dataset
        .where(type: "AAAA", name: hostname + ".")
        .empty?
  end

  def hostname
    if dns_zone
      return "#{name}.#{hostname_suffix}" if hostname_version == "v1"

      "#{name}.#{ubid}.#{hostname_suffix}"
    else
      representative_server.vm.ip4_string
    end
  end

  def private_hostname
    if dns_zone
      if hostname_version == "v3"
        "#{name}.#{ubid}.private.#{hostname_suffix}"
      else
        "private.#{hostname}"
      end
    else
      representative_server.vm.private_ipv4_string
    end
  end

  def cert_hostname
    if dns_zone && hostname_version == "v3"
      "*.#{ubid}.#{hostname_suffix}"
    else
      hostname
    end
  end

  def cert_private_hostname
    if dns_zone && hostname_version == "v3"
      "*.#{ubid}.private.#{hostname_suffix}"
    else
      private_hostname
    end
  end

  def identity
    "#{ubid}.#{hostname_suffix}"
  end

  def libpq_ssl_params(channel_binding: true, publicly_signed: uses_publicly_signed_certificates?)
    ssl_params = {"sslmode" => "require"}
    ssl_params["channel_binding"] = "require" if channel_binding
    if publicly_signed
      ssl_params["sslmode"] = "verify-full"
      ssl_params["sslrootcert"] = "system"
    end
    ssl_params
  end

  private def base_connection_string(hostname)
    URI::Generic.build2(
      scheme: "postgres",
      userinfo: "postgres:#{URI.encode_uri_component(superuser_password)}",
      host: hostname,
      port: 5432,
      path: "/postgres",
      query: libpq_ssl_params.map { it.join("=") }.join("&"),
    ).to_s
  end

  def connection_string
    base_connection_string(hostname)
  end

  def private_connection_string
    base_connection_string(private_hostname)
  end

  def replication_connection_string(application_name:)
    query_parameters = {
      sslrootcert: (root_cert_1 && root_cert_2) ? "/etc/ssl/certs/server-ca.crt" : "system",
      sslcert: "/etc/ssl/certs/client.crt",
      sslkey: "/etc/ssl/certs/client.key",
      sslmode: dns_zone ? "verify-full" : "require",
      dbname: "postgres",
      application_name:,
      tcp_user_timeout: 30000,
    }
    query_parameters = query_parameters.map { |k, v| "#{k}=#{v}" }.join("&")

    URI::Generic.build2(scheme: "postgres", userinfo: "ubi_replication", host: private_hostname, query: query_parameters).to_s
  end

  def requested_availability_zone_id
    required_availability_zone_id || preferred_availability_zone_id
  end

  def availability_zone_required?
    !required_availability_zone_id.nil?
  end

  def requested_availability_zone_suffix
    return unless (zone_id = requested_availability_zone_id)

    suffix = location.location_azs_dataset.where(zone_id:).get(:az)
    fail "#{location.name} has no availability zone #{zone_id}" if suffix.nil? && availability_zone_required?
    suffix
  end

  def provision_new_standby
    Prog::Postgres::PostgresServerNexus.assemble(
      resource_id: id,
      timeline_id: effective_timeline.id,
      timeline_access: "fetch",
      **new_server_exclusion_filters.to_h,
    )
  end

  def target_standby_count
    Option::POSTGRES_HA_OPTIONS[ha_type].standby_count
  end

  def target_server_count
    target_standby_count + 1
  end

  def has_enough_fresh_servers?
    if version.to_i < target_version.to_i
      !upgrade_candidate_server.nil?
    elsif family_migration_in_progress?
      !family_migration_candidate.nil?
    else
      servers.count { !it.needs_recycling? } >= target_server_count
    end
  end

  def has_enough_ready_servers?
    if version.to_i < target_version.to_i
      upgrade_candidate_server&.strand&.label == "wait"
    elsif family_migration_in_progress?
      family_migration_candidate&.strand&.label == "wait"
    else
      servers.count { !it.needs_recycling? && it.strand.label == "wait" } >= target_server_count
    end
  end

  def family_migration_in_progress?
    return false if read_replica?
    representative_server.image_family != target_image_family
  end

  def family_migration_candidate
    target_family_standbys.max_by(&:created_at)
  end

  def target_family_standbys
    servers.reject { it.is_representative || it.retired_set? || it.recycle_unavailable_server_set? || it.image_family != target_image_family }
  end

  # Whether the primary must run synchronous replication (ANY-1 quorum commit).
  def needs_sync_replication?
    ha_type == HaType::SYNC
  end

  def needs_convergence?
    needs_upgrade = version.to_i < target_version.to_i && !ongoing_failover?
    in_use = servers.reject(&:retired_set?)
    in_use.any? { it.needs_recycling? } || in_use.count != target_server_count || needs_upgrade
  end

  def effective_timeline
    read_replica? ? parent.timeline : timeline
  end

  def data_volume_size_gib
    target_storage_size_gib
  end

  DECIMAL_GB_PER_BINARY_GIB = (1024**3) / 1_000_000_000.0

  # On AWS, target_storage_size_gib is instance-store capacity in decimal GB.
  # Convert to binary GiB before comparing against df-measured sizes. GCP and
  # metal are already binary GiB.
  def target_storage_capacity_gib
    if location.aws?
      target_storage_size_gib / DECIMAL_GB_PER_BINARY_GIB
    else
      target_storage_size_gib.to_f
    end
  end

  def latest_backup_too_large_for_target?
    limit = target_storage_capacity_gib
    current = representative_server&.storage_size_gib
    limit *= STORAGE_SCALE_DOWN_MAX_USAGE_RATIO if current && data_volume_size_gib < current
    effective_timeline.latest_backup_size_in_gib > limit
  end

  # Whether a server restored from the latest backup must replay more WAL
  # than the backup holds, in which case restoring a fresh backup is faster.
  def wal_since_latest_backup_too_large?
    timeline = effective_timeline
    return false unless (backup_lsn = timeline.latest_backup_lsn)
    return false unless (leader = timeline.leader) && (current_lsn = leader.last_known_lsn)
    leader.lsn_diff(current_lsn, backup_lsn) > timeline.latest_backup_size_in_gib * 1024**3
  end

  # A scale down is only allowed if the current disk usage stays below this
  # fraction of the requested storage size.
  STORAGE_SCALE_DOWN_MAX_USAGE_RATIO = 0.8

  # Current disk usage of the representative server in GiB, or nil if there
  # are no recent metrics. A scale down is refused while this is nil, because
  # there is no way to tell whether the data fits.
  def observed_disk_usage_gib
    return unless (percent = representative_server.observed_disk_usage_percent)
    percent * representative_server.storage_size_gib / 100.0
  end

  # Whether usage_gib fits in target_storage_size_gib with the headroom a
  # scale down requires. Callers pass usage_gib in, so that checking many
  # sizes queries the metrics only once.
  def storage_size_fits_usage?(target_storage_size_gib, usage_gib)
    target_storage_size_gib * STORAGE_SCALE_DOWN_MAX_USAGE_RATIO >= usage_gib
  end

  def in_maintenance_window?
    return true if maintenance_window_start_at.nil?
    now = Time.now.utc
    offset = (now.hour - maintenance_window_start_at) % 24
    return false unless offset < MAINTENANCE_DURATION_IN_HOURS
    return true if maintenance_window_days_bitmask.zero?

    # Check the day the window opened at, in case window crosses the midnight
    bit = ((now - offset * 3600).wday + 6) % 7
    maintenance_window_days_bitmask[bit] == 1
  end

  def pending_platform_maintenance?
    !Semaphore.where(strand_id: servers_dataset.select(:id), name: "recycle").empty?
  end

  # Returns array of any DNS record lookup failures
  def check_all_dns_records
    return [].freeze unless dns_zone && (vm = representative_server&.vm)

    record_name = hostname
    nameservers = dns_zone.dns_servers(eager: :vms).flat_map { it.vms.map(&:ip4_string) }

    DnsChecker.open(nameservers) do |dns|
      if location.aws?
        dns.check(:CNAME, record_name, vm.aws_instance.ipv4_dns_name + ".")
      else
        dns.check(:A, record_name, vm.ip4_string)

        unless dns_zone.records_dataset.where(type: "AAAA", name: record_name + ".").empty?
          dns.check(:AAAA, record_name, vm.ip6_string)
        end
      end

      private_dns_records.each { |type, data| dns.check(type, private_hostname, data) }
    end
  end

  # This may return nil if the customer has destroyed the firewall or
  # detached it from the private subnet.
  def customer_firewall
    private_subnet.firewalls_dataset.first(name: "#{ubid}-firewall")
  end

  def internal_firewall
    Firewall.first(project_id: Config.postgres_service_project_id, name: "#{ubid}-internal-firewall")
  end

  PG_FIREWALL_RULE_PORT_RANGES = [Sequel.pg_range(5432..5432), Sequel.pg_range(6432..6432)].freeze

  def internal_firewall_rules
    pg_cidrs = [private_subnet.net4.to_s, private_subnet.net6.to_s] + Config.postgres_internal_firewall_cidrs
    rules = pg_cidrs.flat_map { |cidr| PG_FIREWALL_RULE_PORT_RANGES.map { |port_range| {cidr:, port_range:} } }
    rules += Config.control_plane_outbound_cidrs.map { {cidr: it, port_range: Sequel.pg_range(22..22)} } if mgmt_ssh_via_user_security_group?
    rules
  end

  def remove_unneeded_internal_ssh_rules
    return if mgmt_ssh_via_user_security_group?

    ssh_rules = internal_firewall.firewall_rules_dataset.where(port_range: Sequel.pg_range(22..22))
    private_subnet.apply_firewalls unless ssh_rules.destroy.zero?
  end

  def pg_firewall_rules(firewall: customer_firewall)
    return [] unless firewall

    pg_firewall_rules_dataset(firewall:).all
  end

  def pg_firewall_rule(id, firewall: customer_firewall)
    pg_firewall_rules_dataset(firewall:).first(id:)
  end

  def pg_firewall_rules_dataset(firewall: customer_firewall)
    firewall.firewall_rules_dataset
      .where(port_range: PG_FIREWALL_RULE_PORT_RANGES)
      .order(:cidr, :port_range)
  end

  def ca_certificates
    [root_cert_1, root_cert_2].join("\n") if root_cert_1 && root_cert_2
  end

  def client_ca_certificates
    [client_root_cert_1, client_root_cert_2].join("\n") if client_root_cert_1 && client_root_cert_2
  end

  # refresh_certificates drops root_cert_1 from the CA bundles this long
  # before it expires.
  ROOT_RETIREMENT_LEAD = 60 * 60 * 24 * 30 * 5

  def signing_key
    active_signing_key(root_cert_1, root_cert_key_1, root_cert_2, root_cert_key_2, 60 * 60 * 24 * 365)
  end

  def client_signing_key
    # A client certificate must expire at least a month before its root
    # leaves ca.crt.
    active_signing_key(client_root_cert_1, client_root_cert_key_1, client_root_cert_2, client_root_cert_key_2, Validation::MAX_POSTGRES_CLIENT_CERT_DURATION + ROOT_RETIREMENT_LEAD + 60 * 60 * 24 * 30)
  end

  private def active_signing_key(cert_pem_1, key_pem_1, cert_pem_2, key_pem_2, signing_lead)
    root_cert = OpenSSL::X509::Certificate.new(cert_pem_1)
    root_cert_key = OpenSSL::PKey::EC.new(key_pem_1)
    if root_cert.not_after < Time.now + signing_lead
      root_cert = OpenSSL::X509::Certificate.new(cert_pem_2)
      root_cert_key = OpenSSL::PKey::EC.new(key_pem_2)
    end
    [root_cert, root_cert_key]
  end

  def validate
    super
    validates_includes(0..23, :maintenance_window_start_at, allow_nil: true, message: "must be between 0 and 23")
    validates_includes(0..127, :maintenance_window_days_bitmask, allow_nil: true, message: "must be between 0 and 127")
  end

  # An empty list means the window applies every day (the bitmask is 0).
  def maintenance_window_day_names
    DAYS_OF_WEEK.each_with_index.filter_map { |d, i| d if maintenance_window_days_bitmask[i] == 1 }
  end

  # [day, checked] pairs for the maintenance window days.
  def maintenance_window_day_options_state
    DAYS_OF_WEEK.each_with_index.map { |day, i| [day, maintenance_window_days_bitmask[i] == 1] }
  end

  # Human readable window, such as "Mon, Thu, 22:00 - 00:00 (UTC)", or nil if
  # no maintenance window is set.
  def maintenance_window_label
    return unless (start_at = maintenance_window_start_at)
    hours = self.class.maintenance_hour_options[start_at][1]
    days = maintenance_window_day_names
    days.empty? ? hours : "#{days.map(&:capitalize).join(", ")}, #{hours}"
  end

  def backup_window_overlaps_maintenance_window?
    return false unless representative_server.primary? && (backup_start = timeline.backup_window_start_at)

    backup_start_hours_overlapping_maintenance_window(timeline.backup_period_hours).include?(backup_start)
  end

  def backup_start_hours_overlapping_maintenance_window(period)
    return [] unless maintenance_window_start_at

    step = period.gcd(24)
    maintenance_remainders = Array.new(MAINTENANCE_DURATION_IN_HOURS) { (maintenance_window_start_at + it) % step }
    (0...24).select { maintenance_remainders.include?(it % step) }
  end

  def read_replica?
    parent_id && restore_target.nil?
  end

  # nil when backup downloads are available; otherwise a user-facing message explaining
  # why, which the route raises and the view branches on, so the two never drift.
  def backup_download_unavailable_message
    return "Backup downloads are not supported for read replicas. Request credentials on the primary database." if read_replica?
    return "Backup downloads are not supported for GCP-hosted PostgreSQL databases." if timeline.location.gcp?

    unavailable = "Backup downloads are not available for this PostgreSQL database."
    return unavailable unless timeline.location.aws? || project.get_ff_postgres_backup_download_minio
    # In instance-profile mode the bucket policy is attached to the Postgres VM role
    # rather than a static writer user, so there is no credential for GetFederationToken
    # to federate a download session from.
    return unavailable if timeline.location.aws? && Config.aws_postgres_iam_access

    nil
  end

  def ongoing_failover?
    servers.any? { it.taking_over? }
  end

  def fully_replicated?
    standbys = servers.select { !it.is_representative && !it.retired_set? && !it.destroy_set? && it.strand.label == "wait" && it.synchronization_status == "ready" }
    standbys.count >= target_standby_count && standbys.all? { representative_server.streaming_to?(it) }
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
    false
  end

  def committed_take_over_servers_dataset
    servers_dataset
      .where(is_representative: false, id: Strand.where(label: PostgresServer::TAKE_OVER_COMMITTED_LABELS).select(:id))
      .exclude(id: Semaphore.where(name: "retired").select(:strand_id))
  end

  def page_failover_blocked(reason)
    Prog::PageNexus.assemble("#{ubid} failover is blocked: #{[reason, *servers.filter_map(&:return_note)].join(". ")}", ["PGFailoverBlocked", id], ubid, resource_id: id, severity: "critical")
  end

  def resolve_failover_blocked_page
    Page.from_tag_parts("PGFailoverBlocked", id)&.incr_resolve
  end

  def page_planned_failover_aborted(reason)
    Prog::PageNexus.assemble("#{ubid} planned failover was aborted: #{reason}", ["PGPlannedFailoverAborted", id], ubid, resource_id: id, severity: "warning")
  end

  def resolve_planned_failover_aborted_page
    Page.from_tag_parts("PGPlannedFailoverAborted", id)&.incr_resolve
  end

  def server_incr(*semaphores)
    server_ids = servers.map(&:id)
    semaphores.map do
      Semaphore.incr(server_ids, it)
    end
  end

  def upgrade_stage
    workflow = strand.children_dataset.first(prog: "Postgres::ConvergePostgresResource")
    return unless workflow
    return "start" if workflow.label == "upgrade_failed" && !workflow.semaphores_dataset.where(name: "retry_upgrade").empty?

    workflow.label
  end

  def upgrade_status
    if upgrade_stage == "upgrade_failed"
      "failed"
    elsif target_version != version
      "running"
    else
      "not_running"
    end
  end

  # Postgres on the upgrade candidate belongs to the upgrade from the fence of
  # the primary until the new version is recorded, or until a failure is handled.
  def being_upgraded?(server)
    return false if server.is_representative

    case upgrade_stage
    when "wait_fence_primary", "upgrade_standby", "update_metadata"
      server == upgrade_candidate_server
    when "upgrade_failed"
      server == upgrade_candidate_server && representative_server.strand.label == "wait_in_fence" && !representative_server.unfence_set?(cached: false)
    else
      false
    end
  end

  def upgrade_failure
    strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed")
      .exclude(id: Semaphore.where(name: "retry_upgrade").select(:strand_id))
      .get(:stack)&.first || {}
  end

  def upgrade_retryable?(failure: upgrade_failure)
    failure["upgrade_retryable"] == true && ready_for_upgrade_retry?
  end

  def ready_for_upgrade_retry?
    representative_server.strand.label == "wait" && !representative_server.fence_set?(cached: false) && !ongoing_failover?
  end

  def retry_upgrade
    DB.transaction do
      lock!
      workflow = strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed").for_update.first
      fail Validation::ValidationFailed.new({upgrade: "This upgrade cannot be retried while the database is unavailable or requires recovery"}) unless workflow && upgrade_retryable?

      Semaphore.incr(workflow.id, :retry_upgrade)
    end
  end

  def can_upgrade?
    target_version.to_i < Option::POSTGRES_VERSION_OPTIONS.map(&:to_i).max
  end

  def ready_for_read_replica?
    !needs_convergence? && !PostgresTimeline.earliest_restore_time(timeline).nil?
  end

  def update_target_sizes_with_replicas(target_vm_size:, target_storage_size_gib:, **extra)
    target_vm_size_changing = self.target_vm_size != target_vm_size
    update(target_vm_size:, target_storage_size_gib:, **extra)
    read_replicas_dataset.update(target_vm_size:, target_storage_size_gib:)
    return unless target_vm_size_changing
    clamp_shared_memory_percent(target_vm_size)
    servers.each(&:decr_ignore_instance_size_mismatch)
    read_replicas.each do |rr|
      rr.clamp_shared_memory_percent(target_vm_size)
      rr.servers.each(&:decr_ignore_instance_size_mismatch)
    end
  end

  # Adjust shared memory percent for small VM sizes.
  def clamp_shared_memory_percent(target_vm_size)
    requested = user_config["ubicloud.shared_memory_percent"]
    return unless requested

    max = Validation.postgres_max_shared_memory_percent(Option::POSTGRES_SIZE_OPTIONS[target_vm_size].memory_gib)
    return if Integer(requested) <= max

    update(user_config: user_config.merge("ubicloud.shared_memory_percent" => max.to_s))
  end

  def handle_storage_auto_scale
    begin
      disk_usage_percent = representative_server.disk_usage_percent
    rescue
      Clog.emit("Failed to check disk usage for #{ubid}, skipping storage auto-scale check", representative_server)
      return
    end

    # Clear semaphores only when usage drops at least 5% below threshold to avoid spurious emails
    [90, 85, 80].each {
      send("decr_storage_auto_scale_action_performed_#{it}") if disk_usage_percent <= it - 5
    }

    if disk_usage_percent <= 75
      Page.from_tag_parts("PGStorageAutoScaleMaxSize", id)&.incr_resolve
      Page.from_tag_parts("PGStorageAutoScaleQuotaInsufficient", id)&.incr_resolve
      Page.from_tag_parts("PGStorageAutoScaleCanceled", id)&.incr_resolve
      decr_storage_auto_scale_canceled
    end

    return if disk_usage_percent < 80
    return if disk_usage_percent < 85 && storage_auto_scale_action_performed_80_set?
    return if disk_usage_percent < 90 && storage_auto_scale_action_performed_85_set?
    return if storage_auto_scale_action_performed_90_set?

    # data_volume_size_gib being bigger than representative server's storage
    # size means storage auto-scale is in progress, so we should not trigger
    # another auto-scale or send warning emails.
    return if representative_server.storage_size_gib < data_volume_size_gib

    next_option = next_storage_auto_scale_option

    extra_email_content = if storage_auto_scale_canceled_set?
      :canceled_previously
    elsif next_option.nil?
      Prog::PageNexus.assemble("#{ubid} high disk usage #{disk_usage_percent}%. No further auto-scaling possible.", ["PGStorageAutoScaleMaxSize", id], ubid, resource_id: id, severity: "info")
      :at_max_size
    elsif !project.quota_available?("PostgresVCpu", vcpu_delta(next_option))
      Prog::PageNexus.assemble("#{ubid} high disk usage #{disk_usage_percent}%. Quota insufficient for auto-scale.", ["PGStorageAutoScaleQuotaInsufficient", id], ubid, resource_id: id, severity: "info")
      :quota_insufficient
    end

    [90, 85, 80].each {
      send("incr_storage_auto_scale_action_performed_#{it}") if disk_usage_percent >= it && !send("storage_auto_scale_action_performed_#{it}_set?")
    }

    if disk_usage_percent < 90
      send_storage_auto_scale_warning_notification(disk_usage_percent, next_option, extra_email_content)
    else
      if next_option
        target_vm_size = next_option["size"]
        target_storage_size_gib = next_option["storage_size"]

        unless storage_auto_scale_canceled_set?
          update_target_sizes_with_replicas(target_vm_size:, target_storage_size_gib:)
        end
      end

      send_storage_auto_scale_started_notification(disk_usage_percent, next_option, extra_email_content)
    end
  end

  def next_storage_auto_scale_option
    option_tree, parents = PostgresResource.generate_postgres_options(project, location:)
    all_storage_size_options = OptionTreeGenerator.generate_allowed_options("storage_size", option_tree, parents)

    current_vm_size = Option::POSTGRES_SIZE_OPTIONS[vm_size]
    vcpu_count = current_vm_size.vcpu_count
    family = current_vm_size.family
    allowed_families = [family]
    allowed_families << "standard" if family == "hobby"

    all_storage_size_options.select { allowed_families.include?(it["family"]) && Option::POSTGRES_SIZE_OPTIONS[it["size"]].vcpu_count >= vcpu_count && it["storage_size"] > representative_server.storage_size_gib }
      .min_by { [Option::POSTGRES_SIZE_OPTIONS[it["size"]].vcpu_count, it["storage_size"]] }
  end

  def vcpu_delta(target_option)
    current_vcpu = Option::POSTGRES_SIZE_OPTIONS[vm_size].vcpu_count
    new_vcpu = Option::POSTGRES_SIZE_OPTIONS[target_option["size"]].vcpu_count
    vcpu_delta = new_vcpu - current_vcpu

    total_server_count = target_server_count + read_replicas.sum(&:target_server_count)
    vcpu_delta * total_server_count
  end

  def storage_auto_scale_lock_key
    Digest::SHA2.digest(id).unpack1("q>").abs
  end

  def can_cancel_storage_auto_scale?
    return false if storage_auto_scale_canceled_set? || storage_auto_scale_not_cancellable_set? || !storage_auto_scale_action_performed_90_set?

    converge_strand = strand.children_dataset.first(prog: "Postgres::ConvergePostgresResource")
    return false unless converge_strand

    ["start", "provision_servers", "wait_servers_to_be_ready", "wait_for_maintenance_window"].include?(converge_strand.label)
  end

  def cancel_storage_auto_scale
    DB.transaction do
      # Try to acquire advisory lock to prevent race with failover
      unless DB.get(Sequel.function(:pg_try_advisory_xact_lock, storage_auto_scale_lock_key))
        return false
      end

      return false unless can_cancel_storage_auto_scale?

      current_storage_size_gib = representative_server.storage_size_gib
      update_target_sizes_with_replicas(target_vm_size: vm_size, target_storage_size_gib: current_storage_size_gib)

      incr_storage_auto_scale_canceled

      Prog::PageNexus.assemble("#{ubid} storage auto-scale canceled by user", ["PGStorageAutoScaleCanceled", id], ubid, resource_id: id, severity: "info")

      send_storage_auto_scale_canceled_notification

      true
    end
  end

  def send_storage_auto_scale_warning_notification(usage_percent, next_option, extra_content)
    body = [
      "Your PostgreSQL database '#{name}' (#{ubid}) has reached #{usage_percent}% disk usage.",
      "You are currently using #{storage_size_gib * usage_percent / 100} of #{storage_size_gib} GB of storage.",
    ]

    if [:canceled_previously, :at_max_size, :quota_insufficient].include?(extra_content)
      body << "Automated disk scaling is normally triggered when disk usage exceeds 90%."
      body << if extra_content == :canceled_previously
        "However, you previously canceled auto-scaling, so auto-scaling will stay deactivated until disk usage drops below 80%."
      elsif extra_content == :at_max_size
        "However, your database has already reached the maximum available storage size, so auto-scaling cannot proceed."
      else
        "However, your project does not have sufficient quota, so auto-scaling cannot proceed."
      end
      body << "Please free up disk space or contact support for assistance."
    else
      body << "When disk usage reaches 90%, storage will be automatically increased to #{next_option["storage_size"]} GB."
      if next_option["size"] != vm_size
        body << "Since your current instance size does not support the new storage size, the instance will also be upgraded from #{vm_size} to #{next_option["size"]}."
      end
      body << "Disk scaling requires a cutover to a new server, which will result in a short downtime, typically less than a minute. The scaling operation will be triggered automatically once disk usage reaches 90%."
      body << "If you wish to scale sooner or have any questions, please contact support."
      body << "Your database also has read replica(s), which will be scaled alongside the primary instance." if read_replicas.any?
    end

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Storage Warning: #{name} at #{usage_percent}% capacity",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  def send_storage_auto_scale_started_notification(usage_percent, next_option, extra_content)
    body = [
      "Your PostgreSQL database '#{name}' (#{ubid}) has reached #{usage_percent}% disk usage.",
      "You are currently using #{storage_size_gib * usage_percent / 100} of #{storage_size_gib} GB of storage.",
    ]

    if [:canceled_previously, :at_max_size, :quota_insufficient].include?(extra_content)
      body << "Auto-scaling would normally begin at this threshold."
      body << if extra_content == :canceled_previously
        "However, you previously canceled auto-scaling, so auto-scaling will stay deactivated until disk usage drops below 80%."
      elsif extra_content == :at_max_size
        "However, your database has already reached the maximum available storage size."
      else
        "However, your project does not have sufficient quota."
      end
      body << "Immediate action required. Please free up disk space or contact support."
    else
      body << "Auto-scaling has been initiated. Storage is being increased from #{storage_size_gib} GB to #{next_option["storage_size"]} GB."
      if next_option["size"] != vm_size
        body << "Also, the instance is being upgraded from #{vm_size} to #{next_option["size"]}."
      end

      body << "We are currently preparing a new server with increased storage. The preparation time depends on the size of your database, and you may continue using the database as usual during this process."
      body << "Once the new server is ready, we will automatically cut over to it. If you have a maintenance window configured, the cutover will be scheduled accordingly. The expected downtime is typically less than one minute."
      body << "If this is not a good time for the cutover, you can cancel the auto-scaling before the new server is ready. Please go to the database's settings page to cancel if needed."

      body << "Your database also has read replica(s), which will be scaled alongside the primary instance." if read_replicas.any?
    end

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Auto-Scaling: #{name}",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  def send_storage_auto_scale_canceled_notification
    body = [
      "Auto-scaling for your PostgreSQL database '#{name}' (#{ubid}) has been canceled as requested.",
      "Automatic scale-up will not be re-triggered until disk usage drops below 80% and rises again.",
      "The target configuration has been reset to the current values:",
      "Storage: #{representative_server.storage_size_gib} GB",
      "Instance size: #{vm_size}",
      "Please note that if disk usage reaches to 100%, database would become unavailable.",
      "We recommend freeing up disk space or contacting support to discuss other options.",
    ]

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Auto-Scaling Canceled: #{name}",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  def send_failover_notification(mode:)
    return if Config.staging

    planned = mode == "planned"
    return unless planned || Config.postgres_unplanned_failover_notification_enabled

    body = [
      "A standby server has been promoted to primary for your PostgreSQL database '#{name}' (#{ubid}).",
    ]

    body << if planned
      "The promotion happened as part of maintenance or a configuration change."
    else
      "The primary server became unavailable, so a standby took over."
    end

    body << "Connections were briefly interrupted while the standby took over."

    Util.send_email(
      accounts_with_access,
      planned ? "PostgreSQL Planned Maintenance: #{name}" : "PostgreSQL Failover: #{name}",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  # Returns emails for accounts with access
  def accounts_with_access
    Authorization.allowed_accounts_dataset(project.id, "Postgres:view", self).distinct.select_map(:email)
  end

  def self.generate_postgres_options(project, location: nil)
    options = OptionTreeGenerator.new

    options.add_option(name: "name")

    available_families_and_sizes_by_location = {}
    options.add_option(name: "location", values: location || postgres_locations(project))

    options.add_option(name: "family", values: Option::POSTGRES_FAMILY_OPTIONS.keys, parent: "location") do |location, family|
      (available_families_and_sizes_by_location[location.name] ||= available_families_and_sizes(location, project)).any? { |f, _| f == family }
    end

    options.add_option(name: "size", values: Option::POSTGRES_SIZE_OPTIONS.keys, parent: "family") do |location, family, size|
      next false unless Option::POSTGRES_SIZE_OPTIONS[size].family == family
      available_families_and_sizes_by_location[location.name].include?([family, size])
    end

    storage_size_options = Option::POSTGRES_STORAGE_SIZE_OPTIONS +
      Option::AWS_STORAGE_SIZE_OPTIONS.merge(Option::GCP_STORAGE_SIZE_OPTIONS)
        .values
        .flat_map { |h| h.values.flatten }
    storage_size_options.uniq!
    storage_size_options.sort!
    options.add_option(name: "storage_size", values: storage_size_options, parent: "size") do |location, family, size, storage_size|
      vcpu_count = Option::POSTGRES_SIZE_OPTIONS[size].vcpu_count
      storage_sizes(location, family, vcpu_count).include?(storage_size)
    end

    options.add_option(name: "version", values: Option::POSTGRES_VERSION_OPTIONS) do |version|
      Option::POSTGRES_VERSION_OPTIONS.include?(version)
    end

    options.add_option(name: "ha_type", values: Option::POSTGRES_HA_OPTIONS.keys, parent: "storage_size")

    options.add_option(name: "restrict_by_default", values: %w[false true])

    if project.get_ff_postgres_init_script
      options.add_option(name: "init_script")
    end

    options.serialize
  end

  def setup_log_aggregation
    # Setup only needs to happen if there's a Parseable resource present in the
    # PG service project.
    return unless (client = ParseableResource.client_for_project(Config.postgres_service_project_id))

    client.create_stream(stream_name: ubid)
    client.set_retention(stream_name: ubid, duration_days: ParseableResource::LOG_RETENTION_DAYS)
    client.create_role(role_name: ubid, privileges: [{privilege: "ingestor", resource: {stream: ubid}}])
    password = client.create_user(user_id: ubid, roles: [ubid])
    update(parseable_password: password)
  end

  def self.postgres_locations(project)
    Location.postgres_locations(project.get_ff_visible_postgres_locations) + project.locations
  end

  module HaType
    NONE = "none"
    ASYNC = "async"
    SYNC = "sync"
  end

  def self.ha_type_none
    HaType::NONE
  end

  STANDARD_FLAVOR = "standard"

  # Bumped on its own schedule: a version is offered in POSTGRES_VERSION_OPTIONS
  # for a while before new databases are created with it by default.
  DEFAULT_VERSION = "18"
  LATEST_VERSION = "19"

  def self.default_version
    DEFAULT_VERSION
  end

  MAINTENANCE_DURATION_IN_HOURS = 2
  DAYS_OF_WEEK = %w[mon tue wed thu fri sat sun].freeze
  DAYS_OF_WEEK_BIT = DAYS_OF_WEEK.each_with_index.to_h { |d, i| [d, 1 << i] }.freeze

  def self.maintenance_hour_options
    Array.new(24) do
      [it, "#{"%02d" % it}:00 - #{"%02d" % ((it + MAINTENANCE_DURATION_IN_HOURS) % 24)}:00 (UTC)"]
    end
  end

  def self.maintenance_window_days_mask(names)
    return 0 if names.nil? || names.empty?

    # Days of week are stored as a bitmask and presented to the user
    # as list of short strings stored in DAYS_OF_WEEK
    names.reduce(0) do |mask, name|
      mask | DAYS_OF_WEEK_BIT.fetch(name.to_s.downcase) do
        fail Validation::ValidationFailed.new({maintenance_window_days: "\"#{name}\" is not a valid day. Valid days: #{DAYS_OF_WEEK.join(", ")}"})
      end
    end
  end

  # Minimum boot-image version a server must run to be a major-version upgrade
  # candidate, keyed by image family then target PG version. Version strings are
  # only comparable within a family, so 2604 servers are checked against the
  # 2604 floor (its first published build) rather than the 2204 dates. Keep a
  # subtree for every family in Option::POSTGRES_IMAGE_FAMILIES; a missing
  # family makes metal_upgrade_candidate_server's lookup nil.
  UPGRADE_IMAGE_MIN_VERSIONS = {
    "ubuntu-2204" => {
      "17" => "20240801",
      "18" => "20251021",
      "19" => "20261119.1.2",
    },
    "ubuntu-2604" => {
      "17" => "20260824.1.0",
      "18" => "20260824.1.0",
      "19" => "20261119.1.2",
    },
  }
end

# Table: postgres_resource
# Columns:
#  id                              | uuid                     | PRIMARY KEY
#  created_at                      | timestamp with time zone | NOT NULL DEFAULT now()
#  project_id                      | uuid                     | NOT NULL
#  name                            | text                     | NOT NULL
#  target_vm_size                  | text                     | NOT NULL
#  target_storage_size_gib         | bigint                   | NOT NULL
#  superuser_password              | text                     | NOT NULL
#  root_cert_1                     | text                     |
#  root_cert_key_1                 | text                     |
#  server_cert                     | text                     |
#  server_cert_key                 | text                     |
#  root_cert_2                     | text                     |
#  root_cert_key_2                 | text                     |
#  certificate_last_checked_at     | timestamp with time zone | NOT NULL DEFAULT now()
#  parent_id                       | uuid                     |
#  restore_target                  | timestamp with time zone |
#  ha_type                         | ha_type                  | NOT NULL DEFAULT 'none'::ha_type
#  hostname_version                | text                     | NOT NULL DEFAULT 'v3'::text
#  private_subnet_id               | uuid                     |
#  location_id                     | uuid                     | NOT NULL
#  maintenance_window_start_at     | integer                  |
#  user_config                     | jsonb                    | NOT NULL DEFAULT '{}'::jsonb
#  pgbouncer_user_config           | jsonb                    | NOT NULL DEFAULT '{}'::jsonb
#  tags                            | jsonb                    | NOT NULL DEFAULT '[]'::jsonb
#  target_version                  | text                     | NOT NULL
#  trusted_ca_certs                | text                     |
#  cert_auth_users                 | jsonb                    | NOT NULL DEFAULT '[]'::jsonb
#  client_root_cert_1              | text                     |
#  client_root_cert_key_1          | text                     |
#  client_root_cert_2              | text                     |
#  client_root_cert_key_2          | text                     |
#  client_cert                     | text                     |
#  client_cert_key                 | text                     |
#  parseable_password              | text                     |
#  maintenance_window_days_bitmask | smallint                 | NOT NULL DEFAULT 0
#  preferred_availability_zone_id  | text                     |
#  required_availability_zone_id   | text                     |
#  target_image_family             | text                     | NOT NULL DEFAULT 'ubuntu-2204'::text
#  target_storage_configuration    | jsonb                    |
# Indexes:
#  postgres_server_pkey                               | PRIMARY KEY btree (id)
#  postgres_resource_id_private_subnet_id_uidx        | UNIQUE btree (id, private_subnet_id)
#  postgres_resource_project_id_location_id_name_uidx | UNIQUE btree (project_id, location_id, name)
# Check constraints:
#  at_most_one_availability_zone_request  | (preferred_availability_zone_id IS NULL OR required_availability_zone_id IS NULL)
#  hostname_version_check                 | (hostname_version = ANY (ARRAY['v1'::text, 'v2'::text, 'v3'::text]))
#  target_image_family_check              | (target_image_family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
#  target_storage_configuration_is_object | (target_storage_configuration IS NULL OR jsonb_typeof(target_storage_configuration) = 'object'::text)
#  target_version_check                   | (target_version = ANY (ARRAY['16'::text, '17'::text, '18'::text, '19'::text]))
#  valid_maintenance_window_days_bitmask  | (maintenance_window_days_bitmask >= 0 AND maintenance_window_days_bitmask <= 127)
#  valid_maintenance_windows_start_at     | (maintenance_window_start_at >= 0 AND maintenance_window_start_at <= 23)
# Foreign key constraints:
#  postgres_resource_location_id_fkey       | (location_id) REFERENCES location(id)
#  postgres_resource_private_subnet_id_fkey | (private_subnet_id) REFERENCES private_subnet(id)
# Referenced By:
#  postgres_init_script        | postgres_init_script_id_fkey                          | (id) REFERENCES postgres_resource(id)
#  postgres_log_destination    | postgres_log_destination_postgres_resource_id_fkey    | (postgres_resource_id) REFERENCES postgres_resource(id)
#  postgres_metric_destination | postgres_metric_destination_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
#  private_link_service        | private_link_service_postgres_resource_fkey           | (postgres_resource_id, private_subnet_id) REFERENCES postgres_resource(id, private_subnet_id)

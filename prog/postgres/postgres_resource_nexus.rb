# frozen_string_literal: true

require "forwardable"

require_relative "../../lib/util"

class Prog::Postgres::PostgresResourceNexus < Prog::Base
  subject_is :postgres_resource

  frame_reader :initial_cert_id
  frame_accessor :refresh_cert_id, :current_cert_id, :dns_checked_at,
    :last_wal_to_archive, :unarchived_wal_count, :wal_server_answered_at, :archiving_server_id

  extend Forwardable

  def_delegators :postgres_resource, :representative_server

  def self.assemble(project_id:, location_id:, name:, target_vm_size:, target_storage_size_gib:,
    target_version: nil,
    ha_type: PostgresResource::HaType::NONE, parent_id: nil, tags: [], restore_target: nil, with_firewall_rules: true,
    user_config: {}, pgbouncer_user_config: {}, private_subnet_name: nil, private_subnet_ipv4_range: nil, init_script: nil,
    hostname_version: Config.postgres_hostname_version_default, restore_from_timeline_id: nil,
    target_image_family: Config.postgres_default_image_family,
    preferred_availability_zone_id: nil, required_availability_zone_id: nil)

    unless (project = Project[project_id])
      fail "No existing project"
    end

    unless (location = Location[location_id])
      fail "No existing location"
    end

    if restore_from_timeline_id && parent_id
      fail "Cannot specify both parent_id and restore_from_timeline_id"
    end

    if (preferred_availability_zone_id || required_availability_zone_id) && !location.aws?
      fail "Availability zone requests are only supported for AWS locations"
    end

    target_version ||= PostgresResource.default_version if parent_id.nil?

    if restore_from_timeline_id
      unless (timeline = PostgresTimeline[restore_from_timeline_id])
        fail "No existing timeline"
      end

      restore_target &&= validate_restore_target(restore_target, timeline)

      # Invariant: target_image_family must be the family that produced this
      # backup, because its index bytes assume that OS. The only caller that
      # sets restore_from_timeline_id (unarchive) passes the archived
      # representative's family.
      superuser_password = SecureRandom.urlsafe_base64(15)
      timeline_id = timeline.id
      timeline_access = "fetch"
    elsif parent_id.nil?
      superuser_password = SecureRandom.urlsafe_base64(15)
      timeline_id = Prog::Postgres::PostgresTimelineNexus.assemble(location_id: location.id, backup_from_standby: !!project.get_ff_postgres_backup_from_standby_default).id
      timeline_access = "push"
    else
      unless (parent = PostgresResource[parent_id])
        fail "No existing parent"
      end

      restore_target &&= validate_restore_target(restore_target, parent.timeline)
    end

    DB.transaction do
      if parent
        # Serializes the password copy against a concurrent reset
        parent.lock!

        if target_version && target_version != parent.version
          fail Validation::ValidationFailed.new({version: "Version must be the same as the parent"})
        end

        superuser_password = parent.superuser_password
        timeline_id = parent.timeline.id
        timeline_access = "fetch"
        target_version = parent.version
        target_image_family = parent.representative_server.image_family
      end

      # Copy of conditions from PostgresResource#uses_publicly_signed_certificates?
      use_publicly_signed_certificates = hostname_version == "v3" &&
        Config.acme_email &&
        location.dns_suffix.to_s.empty? &&
        !project.get_ff_postgres_hostname_override &&
        DnsZone[project_id: Config.postgres_service_project_id, name: Config.postgres_service_hostname_v3]

      if use_publicly_signed_certificates
        strand_frame = {"use_publicly_signed_certificates" => true}
        strand_args = {stack: [strand_frame]}

        postgres_resource_id, cert_id = DB[:presigned_postgres_cert]
          .where(postgres_resource_id: DB[:presigned_postgres_cert]
            .order(:created_at)
            .limit(1)
            .for_update
            .skip_locked
            .select(:postgres_resource_id))
          .returning(:postgres_resource_id, :cert_id)
          .delete
          .first&.values_at(:postgres_resource_id, :cert_id)

        Prog::Vnet::MaintainPresignedPostgresCerts.schedule_strand if postgres_resource_id

        if cert_id
          cert = Cert.with_pk!(cert_id)
          server_cert = cert.cert
          server_cert_key = OpenSSL::PKey::EC.new(cert.csr_key).to_pem
          strand_frame["current_cert_id"] = cert_id
        else
          need_initial_cert_id = true
        end
      end
      postgres_resource_id ||= PostgresResource.generate_uuid

      postgres_resource = PostgresResource.create_with_id(postgres_resource_id,
        project_id:, location_id: location.id, name:, target_vm_size:,
        target_storage_size_gib:, server_cert:, server_cert_key:, superuser_password:,
        ha_type:, target_version:, parent_id:, tags:, restore_target:,
        hostname_version:, user_config:, pgbouncer_user_config:, target_image_family:,
        preferred_availability_zone_id:, required_availability_zone_id:)

      if need_initial_cert_id
        strand_frame["current_cert_id"] = strand_frame["initial_cert_id"] = Prog::Vnet::CertNexus.assemble(
          postgres_resource.cert_hostname,
          postgres_resource.dns_zone.id,
          private_hostname: postgres_resource.cert_private_hostname,
          waiting_strand_id: postgres_resource_id,
          num_auto_restarts: 100,
        ).id
      end

      PostgresInitScript.create_with_id(postgres_resource, init_script:) if init_script && !init_script.empty?

      # Customer firewall, will be attached to created customer subnet
      firewall = Firewall.create(name: "#{postgres_resource.ubid}-firewall", location_id: location.id, description: "Firewall for PostgreSQL database #{postgres_resource.name}", project_id:)
      subnet_name = private_subnet_name || "#{postgres_resource.ubid}-subnet"
      private_subnet = Prog::Vnet::SubnetNexus.assemble(project_id, name: subnet_name, location_id: location.id, firewall_id: firewall.id, ipv4_range: private_subnet_ipv4_range).subject
      private_subnet_id = private_subnet.id
      postgres_resource.update(private_subnet_id:)

      # Internal firewall, will be directly attached to postgres server VMs
      internal_firewall = Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location_id: location.id, description: "Postgres default firewall", project_id: Config.postgres_service_project_id)
      internal_firewall.replace_firewall_rules(postgres_resource.internal_firewall_rules)

      if with_firewall_rules
        firewall.replace_firewall_rules([
          {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(5432..5432)},
          {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(6432..6432)},
          {cidr: "::/0", port_range: Sequel.pg_range(5432..5432)},
          {cidr: "::/0", port_range: Sequel.pg_range(6432..6432)},
        ])
      end

      Prog::Postgres::PostgresServerNexus.assemble(resource_id: postgres_resource.id, timeline_id:, timeline_access:, is_representative: true,
        availability_zone: postgres_resource.requested_availability_zone_suffix, availability_zone_required: postgres_resource.availability_zone_required?)

      strand = Strand.create_with_id(postgres_resource, prog: "Postgres::PostgresResourceNexus", label: "start", **strand_args)

      if project.get_ff_postgres_aws_use_different_azs_for_standbys && location.aws?
        postgres_resource.incr_use_different_az
      end

      strand
    end
  end

  def self.validate_restore_target(restore_target, timeline)
    restore_target = Validation.validate_date(restore_target, "restore_target")
    earliest = timeline.earliest_restore_time
    latest = timeline.latest_restore_time
    fail Validation::ValidationFailed.new({restore_target: "No restorable backup is known at the moment"}) unless earliest
    unless restore_target.between?(earliest.floor, timeline.latest_accepted_restore_time)
      fail Validation::ValidationFailed.new({restore_target: "Restore target must be between #{earliest} and #{latest}"})
    end
    restore_target
  end

  def self.unarchive(postgres_resource_id, with_firewall_rules: true)
    if postgres_resource_id.is_a?(String) && postgres_resource_id.bytesize == 26
      postgres_resource_id = UBID.to_uuid(postgres_resource_id) || fail("Invalid UBID: #{postgres_resource_id}")
    end

    days = PostgresTimeline::BACKUP_BUCKET_EXPIRATION_DAYS
    archived_postgres_resource = DeletedRecord.find_by_id(postgres_resource_id, model_name: "PostgresResource", days:)
    fail "No archived PostgresResource for id #{postgres_resource_id}" unless archived_postgres_resource

    last_n_days = Sequel::CURRENT_TIMESTAMP - Sequel.cast("#{days} days", :interval)
    model_values = Sequel.pg_jsonb_op(:model_values)
    representative_server = {
      Sequel[:model_name] => "PostgresServer",
      model_values.get_text("resource_id") => postgres_resource_id,
      model_values.get_text("is_representative") => "true",
    }
    archived_representative_server = DB[:deleted_record].where(representative_server).where { deleted_at > last_n_days }.first
    fail "No archived representative PostgresServer for id #{postgres_resource_id}" unless archived_representative_server

    timeline_id = archived_representative_server[:model_values]["timeline_id"]
    timeline = PostgresTimeline[timeline_id]
    fail "Original timeline #{timeline_id} no longer exists" unless timeline
    fail "Original timeline #{timeline_id} has no restorable backup" unless PostgresTimeline.earliest_restore_time(timeline) || timeline.backups.any?

    v = archived_postgres_resource[:model_values]
    DB.transaction do
      strand = assemble(
        project_id: v["project_id"],
        location_id: v["location_id"],
        name: v["name"],
        target_vm_size: v["target_vm_size"],
        target_storage_size_gib: v["target_storage_size_gib"],
        target_version: v["target_version"],
        ha_type: v["ha_type"],
        tags: v["tags"] || [],
        user_config: v["user_config"] || {},
        pgbouncer_user_config: v["pgbouncer_user_config"] || {},
        hostname_version: v["hostname_version"],
        restore_from_timeline_id: timeline_id,
        target_image_family: archived_representative_server[:model_values]["image_family"] || "ubuntu-2204",
        with_firewall_rules:,
      )

      postgres_resource = strand.subject
      # assemble omits these customer-config columns; restore from archive.
      # Encrypted columns & metric/log destination secrets aren't archived,
      # and firewall rules are not restored: with_firewall_rules decides
      # whether assemble's defaults are added in their place.
      postgres_resource.update(
        maintenance_window_start_at: v["maintenance_window_start_at"],
        cert_auth_users: v["cert_auth_users"] || [],
        trusted_ca_certs: v["trusted_ca_certs"],
      )

      representative_server = postgres_resource.representative_server
      # Marks the unarchive flow so configure_hash skips recovery_target_time
      # & initialize_database_from_backup uses LATEST. Recovery terminates
      # when WAL is exhausted then promotes; no live primary to follow.
      representative_server.incr_unarchive
      # WAL replay restores role with old password, but assemble generated a
      # fresh one. initial_provisioning clears before configure revisits after
      # promotion, so push new password via semaphore which wait consumes
      representative_server.incr_update_superuser_password

      strand
    end
  end

  def before_run
    when_destroy_set? do
      case strand.label
      when "trigger_pg_current_xact_id_on_parent"
        # child strand budded from parent strand #start, exit to
        # avoid two strands in #destroy
        pop "exiting early due to destroy semaphore"
      when "destroy", "archive_remaining_wal", "wait_children_destroyed"
        # nothing
      else
        postgres_resource.active_billing_records.each(&:finalize)
        hop_destroy
      end
    end
  end

  label def start
    Prog::Postgres::SetupLogAggregation.assemble(postgres_resource.id)

    hop_wait_representative_server
  end

  label def wait_representative_server
    nap 60 unless representative_server.vm.provisioned_at

    postgres_resource.incr_initial_provisioning
    if postgres_resource.parent
      bud self.class, frame, :trigger_pg_current_xact_id_on_parent
    end
    hop_refresh_dns_record
  end

  label def trigger_pg_current_xact_id_on_parent
    pop "parent is gone" unless (parent_server = postgres_resource.parent&.representative_server)
    pop "recovery finished without the parent" if representative_server.strand.label == "wait"

    begin
      parent_server.run_query("SELECT pg_current_xact_id()")
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Could not write WAL on the parent", Util.exception_to_hash(ex, into: {ubid: postgres_resource.ubid, parent_ubid: postgres_resource.parent.ubid}))
      nap 5
    end

    pop "triggered pg_current_xact_id"
  end

  label def refresh_dns_record
    decr_refresh_dns_record

    if (dns_zone = postgres_resource.dns_zone)
      aws = postgres_resource.location.aws?
      vm = representative_server.vm
      record_name = postgres_resource.hostname
      dns_zone.delete_record(record_name:)

      if aws
        dns_zone.insert_record(record_name:, type: "CNAME", ttl: 10, data: vm.aws_instance.ipv4_dns_name + ".")
      else
        dns_zone.insert_record(record_name:, type: "A", ttl: 10, data: vm.ip4_string)
        unless dns_zone.records_dataset.where(type: "AAAA", name: record_name + ".").empty?
          dns_zone.insert_record(record_name:, type: "AAAA", ttl: 10, data: vm.ip6_string)
        end
      end

      unless (private_records = postgres_resource.private_dns_records).empty?
        record_name = postgres_resource.private_hostname
        dns_zone.delete_record(record_name:)
        private_records.each { |type, data| dns_zone.insert_record(record_name:, type: type.to_s, ttl: 10, data:) }
      end

      self.dns_checked_at = Time.now.to_i
    end

    when_initial_provisioning_set? do
      hop_initialize_certificates
    end

    # Without a DNS zone, the server certificate names the IP addresses
    # of the representative server.
    incr_refresh_certificates unless postgres_resource.dns_zone
    hop_wait
  end

  label def initialize_certificates
    # Each root will be valid for 10 years and will be used to generate server
    # certificates between its 4th and 9th years. To simulate this behaviour
    # without excessive branching, we create the very first root certificate
    # with only 5 year validity. So it would look like it is created 5 years
    # ago.

    if use_publicly_signed_certificates?
      # Do not generate root certs if we are using publicly signed certificates.
      # We started a CertNexus strand in assemble, nap until the cert is ready.
      wait_for_public_cert("initial_cert_id") if initial_cert_id
    elsif !postgres_resource.root_cert_1
      # Do not regenerate certificates already present, in case we napped due to a reap.
      postgres_resource.root_cert_1, postgres_resource.root_cert_key_1 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.root_cert_2, postgres_resource.root_cert_key_2 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
      postgres_resource.server_cert, postgres_resource.server_cert_key = create_certificate
    end

    unless postgres_resource.client_root_cert_1
      postgres_resource.client_root_cert_1, postgres_resource.client_root_cert_key_1 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.client_root_cert_2, postgres_resource.client_root_cert_key_2 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
      postgres_resource.client_cert, postgres_resource.client_cert_key = create_client_certificate
    end

    postgres_resource.save_changes
    reap(:wait_servers, nap: 5)
  end

  label def refresh_certificates
    # We stop using root_cert_1 to sign server certificates at the beginning
    # of 9th year of its validity. However it is possible that it is used to
    # sign a server just at the beginning of the 9 year mark, thus it needs
    # to be in the list of trusted roots until that server certificate expires.
    # 10 year - (9 year + 6 months) - (1 month padding) = 5 months. So we will
    # rotate the root_cert_1 with root_cert_2 if the remaining time is less
    # than 5 months.

    if !use_publicly_signed_certificates? && OpenSSL::X509::Certificate.new(postgres_resource.root_cert_1).not_after < Time.now + PostgresResource::ROOT_RETIREMENT_LEAD
      postgres_resource.root_cert_1, postgres_resource.root_cert_key_1 = postgres_resource.root_cert_2, postgres_resource.root_cert_key_2
      postgres_resource.root_cert_2, postgres_resource.root_cert_key_2 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
      PostgresServer.incr_refresh_certificates(server_ids_dataset)
    end

    if OpenSSL::X509::Certificate.new(postgres_resource.client_root_cert_1).not_after < Time.now + PostgresResource::ROOT_RETIREMENT_LEAD
      postgres_resource.client_root_cert_1, postgres_resource.client_root_cert_key_1 = postgres_resource.client_root_cert_2, postgres_resource.client_root_cert_key_2
      postgres_resource.client_root_cert_2, postgres_resource.client_root_cert_key_2 = Util.create_root_certificate(common_name: "#{postgres_resource.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
      PostgresServer.incr_refresh_certificates(server_ids_dataset)
    end

    refresh = false
    if OpenSSL::X509::Certificate.new(postgres_resource.send(use_publicly_signed_certificates? ? :client_cert : :server_cert)).not_after < Time.now + 60 * 60 * 24 * 30
      refresh = true
    end
    when_refresh_certificates_set? do
      refresh = true
    end
    if refresh
      unless use_publicly_signed_certificates?
        postgres_resource.server_cert, postgres_resource.server_cert_key = create_certificate
      end
      postgres_resource.client_cert, postgres_resource.client_cert_key = create_client_certificate
      PostgresServer.incr_refresh_certificates(server_ids_dataset)
    end

    postgres_resource.certificate_last_checked_at = Time.now
    postgres_resource.save_changes

    if use_publicly_signed_certificates? && OpenSSL::X509::Certificate.new(postgres_resource.server_cert).not_after < Time.now + 60 * 60 * 24 * 13
      self.current_cert_id = self.refresh_cert_id = Prog::Vnet::CertNexus.assemble(
        postgres_resource.cert_hostname,
        postgres_resource.dns_zone.id,
        private_hostname: postgres_resource.cert_private_hostname,
        waiting_strand_id: postgres_resource.id,
        wakeup_semaphore: "cert_renewed",
        num_auto_restarts: 100,
      ).id
    end

    decr_refresh_certificates
    hop_wait
  end

  label def wait_servers
    nap 5 unless Strand.where(id: server_ids_dataset).exclude(label: "wait").empty?
    hop_update_billing_records
  end

  label def update_billing_records
    decr_update_billing_records

    if postgres_resource.project.billable
      current_vm_size = Option::POSTGRES_SIZE_OPTIONS[postgres_resource.vm_size]
      vm_family = current_vm_size.family
      vcpu_count = current_vm_size.vcpu_count
      storage_size_gib = representative_server.billed_storage_size_gib
      location = postgres_resource.location

      new_billing_records = postgres_resource.target_server_count.times.flat_map do |index|
        resource_type, slot_prefix, slot_suffix = index.zero? ? ["", "primary", ""] : ["Standby", "standby", "-#{index - 1}"]
        [
          {billing_rate_id: BillingRate.from_resource_properties("Postgres#{resource_type}VCpu", "#{PostgresResource::STANDARD_FLAVOR}-#{vm_family}", location.name, location.byoc)["id"], amount: vcpu_count, slot: "#{slot_prefix}-vcpu#{slot_suffix}"},
          {billing_rate_id: BillingRate.postgres_storage_rate("Postgres#{resource_type}Storage", vm_family, location)["id"], amount: storage_size_gib, slot: "#{slot_prefix}-storage#{slot_suffix}"},
        ]
      end

      existing_billing_records = postgres_resource.active_billing_records.map do |br|
        {billing_rate_id: br.billing_rate_id, amount: br.amount, slot: br.resource_tags["slot"]}
      end

      if new_billing_records.sort_by { it.values } != existing_billing_records.sort_by { it.values }
        postgres_resource.active_billing_records.each(&:finalize)

        new_billing_records.each do |br|
          create_billing_record(billing_rate_id: br[:billing_rate_id], amount: br[:amount], slot: br[:slot])
        end
      end
    end

    decr_initial_provisioning
    hop_wait
  end

  def create_billing_record(billing_rate_id:, amount:, slot:)
    BillingRecord.create(
      project_id: postgres_resource.project_id,
      resource_id: postgres_resource.id,
      resource_name: postgres_resource.name,
      billing_rate_id:,
      amount:,
      resource_tags: {"slot" => slot},
    )
  end

  label def wait
    reap(fallthrough: true)

    if postgres_resource.needs_convergence? && strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").empty?
      bud Prog::Postgres::ConvergePostgresResource, frame, :start
    end

    when_update_billing_records_set? do
      hop_update_billing_records
    end

    when_refresh_dns_record_set? do
      hop_refresh_dns_record
    end

    when_check_disk_usage_set? do
      decr_check_disk_usage
      postgres_resource.handle_storage_auto_scale
    end

    when_cert_renewed_set? do
      wait_for_public_cert("refresh_cert_id")
      postgres_resource.save_changes
      PostgresServer.incr_refresh_certificates(server_ids_dataset)
      decr_cert_renewed
      nap 0
    end

    refresh = false
    if postgres_resource.certificate_last_checked_at < Time.now - 60 * 60 * 24 * (use_publicly_signed_certificates? ? 7 : 30)
      refresh = true
    end
    when_refresh_certificates_set? do
      refresh = true
    end
    if refresh
      register_deadline("wait", 10 * 60, message: "finish refreshing certificates")
      hop_refresh_certificates
    end

    check_all_dns_records

    nap 30
  end

  label def destroy
    private_link_service = postgres_resource.private_link_service
    register_deadline(nil, private_link_service ? 20 * 60 : 5 * 60, message: "finish destroying")

    decr_destroy

    private_link_service&.incr_destroy

    PostgresResource.incr_destroy(strand.children_dataset.select(:id))
    hop_archive_remaining_wal
  end

  WAL_ARCHIVE_PAGE_SECONDS = 15 * 60
  WAL_SERVER_PATIENCE_SECONDS = 2 * 60
  RETIRED_SERVER_PATIENCE_SECONDS = 6 * 60

  label def archive_remaining_wal
    primary = representative_server
    hop_wait_children_destroyed unless primary&.primary? && primary.timeline.blob_storage && primary.timeline.latest_backup_started_at

    when_destroy_without_archiving_set? do
      finish_archiving
    end

    unless wal_server_answered_at
      self.wal_server_answered_at = Time.now.to_i
      register_archive_deadline
    end
    server = PostgresServer[archiving_server_id] || primary

    begin
      if server.primary? || (server.retired_set? && started_to_archive?(server))
        self.last_wal_to_archive ||= server.run_query("SELECT pg_walfile_name(pg_switch_wal())").chomp
        count = Integer(server.run_query(DB[<<~SQL, last: "#{last_wal_to_archive}.ready"]), 10)
          SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready' AND name COLLATE "C" <= :last
        SQL
        finish_archiving if count.zero?

        self.wal_server_answered_at = Time.now.to_i
        register_archive_deadline if count != unarchived_wal_count
        self.unarchived_wal_count = count
      end
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Could not archive the remaining WAL", Util.exception_to_hash(ex, into: {ubid: postgres_resource.ubid}))
      delete_from_stack("last_wal_to_archive") if last_wal_to_archive
    end

    silent_seconds = Time.now.to_i - wal_server_answered_at
    if archiving_server_id
      give_up_archiving if silent_seconds >= RETIRED_SERVER_PATIENCE_SECONDS
    elsif silent_seconds >= WAL_SERVER_PATIENCE_SECONDS
      ask_retired_primary
    end

    nap 5
  end

  def ask_retired_primary
    retired = postgres_resource.servers.find { it.retired_set? && !it.destroy_set? && !it.destroying_set? }
    give_up_archiving unless retired

    Clog.emit("Starting the previous primary to archive the WAL of a postgres resource that is deleted", {ubid: postgres_resource.ubid, retired: retired.ubid, unarchived_wal_count:})
    retired.vm.incr_start if retired.strand.stack.first["retired_vm_stopped"]
    delete_from_stack("last_wal_to_archive", "unarchived_wal_count")
    self.archiving_server_id = retired.id
    self.wal_server_answered_at = Time.now.to_i
    register_archive_deadline
    nap 0
  end

  def started_to_archive?(retired)
    if retired.vm.vm_host
      retired.close_client_ports
      retired.restore_host_link
    end
    return true unless retired.postgres_stopped?

    sshable = retired.vm.sshable
    unless sshable.d_check("start_postgres") == "InProgress"
      retired.prepare_start_without_clients
      sshable.d_run("start_postgres", "sudo", "pg_ctlcluster", retired.version, "main", "start")
    end
    false
  end

  def register_archive_deadline
    register_deadline(nil, WAL_ARCHIVE_PAGE_SECONDS, allow_extension: true, message: "archive the remaining WAL before the deletion")
  end

  def give_up_archiving
    Clog.emit("Deleting a postgres resource with WAL that is not archived", {ubid: postgres_resource.ubid, unarchived_wal_count:})
    finish_archiving
  end

  def finish_archiving
    register_destroy_deadline
    hop_wait_children_destroyed
  end

  def register_destroy_deadline
    register_deadline(nil, postgres_resource.private_link_service ? 20 * 60 : 5 * 60, allow_extension: true, message: "finish destroying")
  end

  label def wait_children_destroyed
    reap(nap: 5) do
      nap 5 unless postgres_resource.private_link_service_dataset.empty?

      postgres_resource.private_subnet.incr_destroy_if_only_used_internally(
        ubid: postgres_resource.ubid,
        vm_ids: postgres_resource.servers_dataset.select(:vm_id),
      )

      postgres_resource.internal_firewall.destroy

      if postgres_resource.parseable_password
        Prog::Postgres::TeardownLogAggregation.assemble(postgres_resource.ubid)
      end

      PostgresServer.incr_destroy(server_ids_dataset)
      Cert.incr_destroy(current_cert_id) if current_cert_id
      postgres_resource.dns_zone&.delete_record(record_name: postgres_resource.hostname)
      # Resolve every page about the resource so none orphans after it is gone.
      Page.incr_resolve(Page.active.for_resource(postgres_resource.id).select(:id))
      postgres_resource.destroy

      pop "postgres resource is deleted"
    end
  end

  def create_certificate
    root_cert, root_cert_key = postgres_resource.signing_key
    # Without a DNS zone, the hostnames are IP addresses.
    san_type = postgres_resource.dns_zone ? "DNS" : "IP"

    Util.create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{postgres_resource.identity}",
      extensions: ["subjectAltName=DNS:#{postgres_resource.identity},#{san_type}:#{postgres_resource.cert_hostname},#{san_type}:#{postgres_resource.cert_private_hostname}", "keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=serverAuth"],
      duration: 60 * 60 * 24 * 30 * 6, # ~6 months
      issuer_cert: root_cert,
      issuer_key: root_cert_key,
    ).map(&:to_pem)
  end

  def create_client_certificate
    issuer_cert, issuer_key = postgres_resource.client_signing_key

    Util.create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{postgres_resource.identity}",
      extensions: ["keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=clientAuth"],
      duration: 60 * 60 * 24 * 30 * 6, # ~6 months
      issuer_cert:,
      issuer_key:,
    ).map(&:to_pem)
  end

  def server_ids_dataset
    postgres_resource.servers_dataset.select(:id)
  end

  def use_publicly_signed_certificates?
    frame["use_publicly_signed_certificates"]
  end

  def wait_for_public_cert(frame_key)
    cert_id = send(frame_key)
    cert = Cert.with_pk!(cert_id)
    unless cert.cert
      when_cert_renewed_set? do
        Prog::PageNexus.assemble("Cert not available after cert_renewed semaphore set for #{postgres_resource.ubid}",
          ["CertRenewal", postgres_resource.id],
          postgres_resource.ubid,
          resource_id: postgres_resource.id)
        # Something is majorly wrong at this point. However, there isn't a point of
        # continuing to retry this code, so after sending the page, decrement the semaphore.
        decr_cert_renewed
        nap(0)
      end

      nap(10 * 60)
    end

    postgres_resource.server_cert = cert.cert
    postgres_resource.server_cert_key = OpenSSL::PKey::EC.new(cert.csr_key).to_pem
    delete_from_stack(frame_key)
  end

  def check_all_dns_records
    return unless postgres_resource.dns_zone

    now = Time.now.to_i
    return if dns_checked_at&.>(now - 300)

    self.dns_checked_at = now
    dns_failures = postgres_resource.check_all_dns_records
    dns_tag = ["PostgreSQL-DNS-Record-Failure", postgres_resource.ubid]

    if dns_failures.empty?
      Page.from_tag_parts(*dns_tag)&.incr_resolve
    else
      Prog::PageNexus.assemble("PostgreSQL DNS record lookup failure", dns_tag, postgres_resource.ubid, resource_id: postgres_resource.id, extra_data: {dns_failures:})
    end
  end
end

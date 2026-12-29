# frozen_string_literal: true

require "forwardable"
require "yaml"

class Prog::Postgres::PostgresServerNexus < Prog::Base
  subject_is :postgres_server
  frame_accessor :disk_usage, :initialize_database_from_backup_try_count, :previous_lsn, :previous_disk_usage,
    :lockout_succeeded, :fenced_by, :interface_removed, :locked_out, :lockout_abandonable, :found_available, :lsn, :take_over_mode,
    :streamed_from_id, :pending_synchronous_standby_ids, :pending_synchronous_lsn, :leaving_since,
    :recovery_ended_lsn, :recovery_ended_since, :archive_silent_since,
    :take_over_blocked_since, :promote_failing_since, :promote_requested, :take_over_failed,
    :retired_vm_stopped, :returning, :return_failing_since, :return_failed,
    :starting_stopped_postgres

  extend Forwardable

  def_delegators :postgres_server, :vm, :resource

  # The first volume must be the boot volume.
  def self.storage_volumes(postgres_resource)
    [
      {encrypted: true, size_gib: Config.postgres_boot_disk_size_gib, vring_workers: 1, track_written: false},
      {encrypted: true, size_gib: postgres_resource.data_volume_size_gib, vring_workers: 1, track_written: false},
    ]
  end

  def self.assemble(resource_id:, timeline_id:, timeline_access:, is_representative: false, exclude_host_ids: [], exclude_availability_zones: [], availability_zone: nil, availability_zone_required: false, exclude_data_centers: [])
    DB.transaction do
      ubid = PostgresServer.generate_ubid
      uuid = ubid.to_uuid

      postgres_resource = PostgresResource[resource_id]
      # For read replicas and representative servers (initial creation), use
      # target_version. For standbys, match the representative server's version
      # so in-place upgrades work correctly.
      server_version = if is_representative || postgres_resource.read_replica?
        postgres_resource.target_version
      else
        postgres_resource.version
      end

      arch = Option::VmSizes.find { it.name == postgres_resource.target_vm_size.gsub("hobby", "burstable") }.arch
      boot_image = postgres_resource.boot_image(server_version, arch, postgres_resource.target_image_family)
      postgres_resource.ensure_management_subnet

      vm_st = Prog::Vm::Nexus.assemble_with_sshable(
        Config.postgres_service_project_id,
        sshable_unix_user: "ubi",
        location_id: postgres_resource.location_id,
        name: ubid.to_s,
        size: postgres_resource.target_vm_size.gsub("hobby", "burstable"),
        storage_volumes: storage_volumes(postgres_resource),
        boot_image:,
        private_subnet_id: postgres_resource.private_subnet_id,
        enable_ip4: true,
        arch:,
        allow_private_subnet_in_other_project: true,
        exclude_host_ids:,
        exclude_availability_zones:,
        availability_zone:,
        availability_zone_required:,
        exclude_data_centers:,
        swap_size_bytes: postgres_resource.target_vm_size.start_with?("hobby") ? 4 * 1024 * 1024 * 1024 : nil,
        use_separate_management_nic: postgres_resource.use_separate_management_nic?,
        waiting_strand_id: (is_representative ? [uuid, resource_id] : uuid),
        management_nic_use_eip: postgres_resource.management_nic_use_eip?,
      )

      synchronization_status = (is_representative && !postgres_resource.read_replica?) ? "ready" : "catching_up"
      postgres_server = PostgresServer.create_with_id(
        uuid,
        resource_id:,
        timeline_id:,
        timeline_access:,
        is_representative:,
        synchronization_status:,
        vm_id: vm_st.id,
        version: server_version,
        image_family: postgres_resource.target_image_family,
      )

      vm_st.subject.add_vm_firewall(postgres_resource.internal_firewall)

      strand = Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "start")
      postgres_server.incr_initial_provisioning
      strand
    end
  end

  def before_run
    when_destroy_set? do
      is_resource_destroying = resource.nil? || resource.destroy_set? || resource.destroying_set?

      if !is_resource_destroying && postgres_server.is_representative
        Clog.emit("Postgres server deletion is cancelled, because it is the representative server of an alive resource; flip is_representative=false (via a proper failover) before destroying.", {ubid: postgres_server.ubid, resource_ubid: resource.ubid})
        decr_destroy
        return
      end

      if !is_resource_destroying && postgres_server.taking_over?
        Clog.emit("Postgres server deletion is cancelled, because it is in the process of taking over the primary role")
        decr_destroy
        return
      end

      hop_destroy unless destroying_set?
    end

    leave_label_for_outage if resource && !initial_provisioning_set? && !destroying_set?
  end

  OUTAGE_SENSITIVE_LABELS = {
    "refresh_certificates" => "refresh_certificates",
    "configure" => "configure",
    "configure_metrics" => "configure_metrics",
    "configure_logs" => "configure_logs",
    "update_superuser_password" => "update_superuser_password",
    "install_rhizome" => "install_rhizome",
    "wait_install_rhizome" => "install_rhizome",
    "run_migrations" => "install_rhizome",
    "fence" => "fence",
    "wait_fence_stop" => "fence",
    "cancel_ongoing_backup" => "configure",
    "backfill_wal_archive" => "configure",
  }.freeze

  def leave_label_for_outage
    return unless (semaphore = OUTAGE_SENSITIVE_LABELS[strand.label])
    return if switch_timeline_on_promote_set?

    when_lockout_set? do
      send(:"incr_#{semaphore}")
      hop_lockout
    end

    when_checkup_set? do
      up = (strand.label == "wait_fence_stop") ? vm.sshable.available? : (restart_set? || available?)
      unless up
        if ["cancel_ongoing_backup", "backfill_wal_archive"].include?(strand.label)
          Prog::PageNexus.assemble("#{postgres_server.ubid} WAL archive backfill after failover was interrupted by an outage",
            ["PGWalArchiveBackfillFailed", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning")
        end
        send(:"incr_#{semaphore}")
        register_deadline("wait", 5 * 60, message: "become available")
        hop_unavailable
      end

      decr_checkup
    end
  end

  def leave_if_down
    yield
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
    incr_checkup
    leave_label_for_outage
    raise
  end

  def return_from_fence
    postgres_server.set_autostart(true)
    decr_unfence
    decr_fence
    incr_configure
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
    raise if vm.sshable.available?

    register_deadline("wait", 5 * 60, message: "become available")
    hop_unavailable
  end

  label def start
    incr_initial_provisioning unless initial_provisioning_set?
    nap 60 unless vm.provisioned_at

    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    register_deadline("wait", 10 * 60, message: "finish setup")

    bud Prog::BootstrapRhizome, {"target_folder" => "postgres", "subject_id" => vm.id, "user" => "ubi", "no_bundler_install" => true}
    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(nap: 5) do
      # Node.js and newer Go releases listen on Multipath TCP when the kernel
      # supports it, but nothing here depends on it. MPTCP listeners are a
      # remote path to CVE-2026-98432, so that exposure costs more than it
      # gives. Turn MPTCP off and let them fall back to plain TCP. This only
      # narrows the exposure: a patched kernel is the fix.
      vm.sshable.cmd("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n")
      vm.sshable.cmd("sudo sysctl --system")
      hop_mount_data_disk
    end
  end

  label def mount_data_disk
    storage_device_paths = postgres_server.storage_device_paths
    case vm.sshable.d_check("format_disk")
    when "Succeeded"
      device_path = if storage_device_paths.count > 1
        vm.sshable.cmd("sudo mdadm --detail --scan | sudo tee -a /etc/mdadm/mdadm.conf")
        vm.sshable.cmd("sudo update-initramfs -u")
        "/dev/md0"
      else
        storage_device_paths.first
      end

      mount_data_device(device_path)
      hop_run_init_script
    when "Failed", "NotStarted"
      if storage_device_paths.count == 1
        vm.sshable.d_run("format_disk", "sudo", "mkfs", "--type", "ext4", storage_device_paths.first)
      else
        vm.sshable.cmd("sudo mdadm --create --verbose /dev/md0 --level=0 --raid-devices=:count :shelljoin_storage_device_paths",
          count: storage_device_paths.count,
          shelljoin_storage_device_paths: storage_device_paths)
        vm.sshable.d_run("format_disk", "sudo", "mkfs", "--type", "ext4", "/dev/md0")
      end
    end

    nap 5
  end

  def data_mount_options
    "defaults,noatime"
  end

  def mount_data_device(device_path)
    # ext4 defaults to reserving 5% of disk for root, cap this to 50 GiB
    blocks_per_gib = 262144 # number of 4 KiB blocks per GiB
    reserve_blocks = [(postgres_server.storage_size_gib * blocks_per_gib * 0.05).to_i, 50 * blocks_per_gib].min
    vm.sshable.cmd("sudo tune2fs :path -r :reserve_blocks", path: device_path, reserve_blocks:)

    vm.sshable.cmd("sudo mkdir -p /dat")
    device_uuid = vm.sshable.cmd("sudo blkid -s UUID -o value :device_path", device_path:).strip
    vm.sshable.cmd("sudo common/bin/add_to_fstab UUID=:device_uuid /dat ext4 :options 0 0", device_uuid:, options: data_mount_options)
    vm.sshable.cmd("mountpoint -q /dat || sudo mount /dat")
  end

  label def run_init_script
    hop_configure_walg_credentials unless resource.init_script
    case vm.sshable.d_check("run_init_script")
    when "Succeeded"
      hop_configure_walg_credentials
    when "Failed", "NotStarted"
      vm.sshable.cmd("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: resource.init_script.init_script.gsub("\r\n", "\n"))
      vm.sshable.cmd("sudo chmod +x postgres/bin/init_script.sh")
      role = if postgres_server.primary?
        "primary"
      elsif postgres_server.read_replica?
        "read_replica"
      elsif postgres_server.standby?
        "standby"
      else
        "restore"
      end
      vm.sshable.d_run("run_init_script", "./postgres/bin/init_script.sh", role, stdin: resource.name)
    end

    nap 5
  end

  label def configure_walg_credentials
    postgres_server.attach_s3_policy_if_needed
    postgres_server.refresh_walg_credentials

    # AttachRolePolicy is eventually consistent on AWS.
    # Wait for wal-g to be able to connect to storage before moving.
    unless postgres_server.walg_credentials_ready?
      register_deadline("wait", 10 * 60, message: "get WAL-G credentials ready")
      nap 5
    end

    hop_initialize_empty_database if postgres_server.primary?
    hop_initialize_database_from_backup
  end

  label def initialize_empty_database
    case vm.sshable.d_check("initialize_empty_database")
    when "Succeeded"
      hop_refresh_certificates
    when "Failed", "NotStarted"
      strict_overcommit = resource.skip_strict_memory_overcommit_set? ? "false" : "true"
      vm.sshable.d_run("initialize_empty_database", "sudo", "postgres/bin/initialize-empty-database", postgres_server.version, strict_overcommit)
    end

    nap 5
  end

  label def initialize_database_from_backup
    case vm.sshable.d_check("initialize_database_from_backup")
    when "Succeeded"
      Page.from_tag_parts("PGInitializeDatabaseFromBackupFailed", postgres_server.id)&.incr_resolve
      delete_from_stack("disk_usage", "initialize_database_from_backup_try_count")
      hop_refresh_certificates
    when "InProgress"
      disk_usage = postgres_server.data_disk_usage
      previous_disk_usage = self.disk_usage || 0
      if disk_usage > previous_disk_usage
        self.disk_usage = disk_usage
        register_deadline("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish initializing database from backup")
      end
    when "Failed", "NotStarted"
      # Replica setup can reach a new timeline before its first backup
      # completes, for example after failover. Rely on the timeline's
      # MissingBackup page while waiting.
      timeline = postgres_server.timeline
      if (postgres_server.standby? || postgres_server.read_replica?) && timeline.latest_backup_lsn.nil? &&
          (timeline.backup_inprogress_server_id || !timeline.any_backup?)
        register_deadline("wait", 10 * 60, allow_extension: true, message: "finish setup")
        nap 60
      end

      previous_try_count = initialize_database_from_backup_try_count || 0
      if previous_try_count >= 3
        Prog::PageNexus.assemble("#{postgres_server.ubid} initialize database from backup failed after 3 attempts",
          ["PGInitializeDatabaseFromBackupFailed", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id)
      end
      self.initialize_database_from_backup_try_count = previous_try_count + 1

      backup_label = if postgres_server.standby? || postgres_server.read_replica? || postgres_server.unarchive_set?
        "LATEST"
      else
        postgres_server.timeline.latest_backup_label_before_target(target: resource.restore_target)
      end
      recovery_mode = if postgres_server.standby? || postgres_server.read_replica?
        "standby"
      else
        # PITR (restore_target) and unarchive terminate recovery once WAL is
        # exhausted; no live primary to follow.
        "recovery"
      end
      strict_overcommit = resource.skip_strict_memory_overcommit_set? ? "false" : "true"
      vm.sshable.d_run("initialize_database_from_backup", "sudo", "postgres/bin/initialize-database-from-backup", postgres_server.version, backup_label, strict_overcommit, recovery_mode)
    end

    nap 5
  end

  label def refresh_certificates
    decr_refresh_certificates

    nap 5 if resource.server_cert.nil? || resource.client_root_cert_1.nil?

    client_ca_bundle = [resource.client_ca_certificates, resource.trusted_ca_certs].compact.join("\n")

    vm.sshable.write_file("/etc/ssl/certs/ca.crt", client_ca_bundle)
    if (ca_certs = resource.ca_certificates)
      # Databases using publicly signed certificates do not need this file.
      vm.sshable.write_file("/etc/ssl/certs/server-ca.crt", ca_certs)
    end
    vm.sshable.write_file("/etc/ssl/certs/server.crt", resource.server_cert)
    vm.sshable.write_file("/etc/ssl/certs/server.key", resource.server_cert_key)
    vm.sshable.write_file("/etc/ssl/certs/client.crt", resource.client_cert)
    vm.sshable.write_file("/etc/ssl/certs/client.key", resource.client_cert_key)

    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/ca.crt && sudo chmod 640 /etc/ssl/certs/ca.crt")
    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/server-ca.crt && sudo chmod 640 /etc/ssl/certs/server-ca.crt") if ca_certs
    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/server.crt && sudo chmod 640 /etc/ssl/certs/server.crt")
    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/server.key && sudo chmod 640 /etc/ssl/certs/server.key")
    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/client.crt && sudo chmod 640 /etc/ssl/certs/client.crt")
    vm.sshable.cmd("sudo chgrp cert_readers /etc/ssl/certs/client.key && sudo chmod 640 /etc/ssl/certs/client.key")

    # MinIO cluster certificate rotation timelines are similar to postgres
    # servers' timelines. So we refresh the wal-g credentials which uses MinIO
    # certificates when we refresh the certificates of the postgres server.
    postgres_server.refresh_walg_credentials

    when_initial_provisioning_set? do
      hop_configure_metrics
    end

    vm.sshable.cmd("sudo -u postgres pg_ctlcluster :version main reload", version:)
    vm.sshable.cmd("sudo systemctl reload pgbouncer@*.service")
    hop_wait
  end

  label def configure_metrics
    vm.sshable.cmd("sudo mkdir -p /usr/local/share/postgresql")
    vm.sshable.write_file("/usr/local/share/postgresql/postgres_exporter_queries.yaml", postgres_exporter_queries_yaml)
    web_config = <<CONFIG
tls_server_config:
  cert_file: /etc/ssl/certs/server.crt
  key_file: /etc/ssl/certs/server.key
CONFIG
    vm.sshable.write_file("/home/prometheus/web-config.yml", web_config, user: "prometheus")

    remote_write = resource.metric_destinations.map do |md|
      entry = {"url" => md.url}
      entry["basic_auth"] = {"username" => md.username, "password" => md.password} if md.username
      entry.merge!(md.options) if md.options
      entry
    end
    metric_destinations = YAML.dump({"remote_write" => remote_write}).delete_prefix("---\n")

    prometheus_config = <<CONFIG
global:
  scrape_interval: 10s
  external_labels:
    ubicloud_resource_id: #{resource.ubid}
    ubicloud_resource_name: #{resource.name}
    ubicloud_resource_role: #{(postgres_server.id == resource.representative_server.id) ? "primary" : "standby"}

scrape_configs:
- job_name: node
  static_configs:
  - targets: ['localhost:9100']
    labels:
      instance: '#{postgres_server.ubid}'
- job_name: postgres
  static_configs:
  - targets: ['localhost:9187']
    labels:
      instance: '#{postgres_server.ubid}'
#{metric_destinations}
CONFIG
    vm.sshable.write_file("/home/prometheus/prometheus.yml", prometheus_config, user: "prometheus")

    metrics_config = postgres_server.metrics_config
    metrics_dir = metrics_config[:metrics_dir]
    vm.sshable.cmd("mkdir -p :metrics_dir", metrics_dir:)
    vm.sshable.write_file("#{metrics_dir}/config.json", metrics_config.to_json, user: :current)

    metrics_service = <<SERVICE
[Unit]
Description=PostgreSQL Metrics Collection
After=postgresql.service

[Service]
Type=oneshot
User=ubi
ExecStart=/home/ubi/common/bin/metrics-collector #{metrics_dir}
TimeoutStartSec=30
StandardOutput=journal
StandardError=journal
SERVICE
    vm.sshable.write_file("/etc/systemd/system/postgres-metrics.service", metrics_service)

    metrics_interval = metrics_config[:interval] || "15s"

    metrics_timer = <<TIMER
[Unit]
Description=Run PostgreSQL Metrics Collection Periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=#{metrics_interval}
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER
    vm.sshable.write_file("/etc/systemd/system/postgres-metrics.timer", metrics_timer)

    vm.sshable.cmd("sudo mkdir -p /var/lib/node_exporter")
    vm.sshable.cmd("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")

    pg_metrics_service = <<SERVICE
[Unit]
Description=Postgres Metrics Collection
After=postgresql.service

[Service]
Type=oneshot
User=ubi_monitoring
# Exec ruby via env, not the script directly: /home/ubi/postgres/bin is 0700
# and CAP_DAC_READ_SEARCH is not effective at execve time. ruby then opens the
# script and the postgres-owned pg_wal/archive_status directory under the
# capability, which is effective at runtime.
AmbientCapabilities=CAP_DAC_READ_SEARCH
NoNewPrivileges=true
ExecStart=/usr/bin/env ruby /home/ubi/postgres/bin/collect-pg-metrics #{postgres_server.version}
TimeoutStartSec=30
StandardOutput=journal
StandardError=journal
SERVICE
    vm.sshable.write_file("/etc/systemd/system/pg-collect-metrics.service", pg_metrics_service)

    pg_metrics_timer = <<TIMER
[Unit]
Description=Run pg-collect-metrics periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER
    vm.sshable.write_file("/etc/systemd/system/pg-collect-metrics.timer", pg_metrics_timer)

    install_network_metering(resource.location.provider)

    vm.sshable.cmd("sudo systemctl daemon-reload")
    # The old User=ubi unit leaves its safe_write_to_file lock and possibly
    # a stale tmp file owned ubi:ubi 0644, which the new user cannot write.
    # The lock used to live in /tmp under a digest name, so drop both paths.
    vm.sshable.cmd("sudo rm -f :old_lock_path :lock_path :tmp_path",
      old_lock_path: "/tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock",
      lock_path: "/var/lib/node_exporter/pg_metrics.prom.tmp.lock",
      tmp_path: "/var/lib/node_exporter/pg_metrics.prom.tmp")

    when_initial_provisioning_set? do
      vm.sshable.cmd("sudo systemctl enable --now postgres_exporter")
      vm.sshable.cmd("sudo systemctl enable --now node_exporter")
      vm.sshable.cmd("sudo systemctl enable --now prometheus")
      vm.sshable.cmd("sudo systemctl enable --now postgres-metrics.timer")
      vm.sshable.cmd("sudo systemctl enable --now pg-collect-metrics.timer")
      vm.sshable.cmd("sudo systemctl enable --now wal-g") if postgres_server.timeline.blob_storage

      hop_configure_logs
    end

    vm.sshable.cmd("sudo systemctl reload postgres_exporter || sudo systemctl restart postgres_exporter")
    vm.sshable.cmd("sudo systemctl reload node_exporter || sudo systemctl restart node_exporter")
    vm.sshable.cmd("sudo systemctl reload prometheus || sudo systemctl restart prometheus")

    hop_wait
  end

  label def configure_logs
    case vm.sshable.d_check("configure_logs")
    when "Succeeded"
      vm.sshable.d_clean("configure_logs")
      when_initial_provisioning_set? do
        hop_configure
      end
      hop_wait
    when "Failed", "NotStarted"
      vm.sshable.d_run("configure_logs", "/home/ubi/postgres/bin/configure-logs", stdin: postgres_server.logs_config.to_json)
    end
    nap 5
  end

  label def configure
    case state = vm.sshable.d_check("configure_postgres")
    when "Succeeded"
      vm.sshable.d_clean("configure_postgres")

      when_initial_provisioning_set? do
        hop_update_superuser_password if postgres_server.primary?
        hop_wait_catch_up if postgres_server.standby? || postgres_server.read_replica?
        hop_wait_recovery_completion
      end

      hop_wait_catch_up if catching_up_standby?

      if postgres_server.primary?
        resource.servers.select { it.standby? && it.synchronization_status == "ready" && it.physical_slot_ready_id != postgres_server.id }.each do |standby|
          standby.incr_use_physical_slot
          standby.incr_configure
        end
      end

      hop_wait
    when "Failed", "NotStarted"
      if state == "Failed" && stopped_at_end_of_recovery?
        vm.sshable.d_clean("configure_postgres")
        hop_wait_recovery_completion
      end

      if postgres_server.use_physical_slot_set?
        postgres_server.update(physical_slot_ready_id: postgres_server.resource.representative_server.id)
        decr_use_physical_slot
      end
      nap 0 if track_synchronous_standbys
      configure_hash = postgres_server.configure_hash
      vm.sshable.d_run("configure_postgres", "sudo", "postgres/bin/configure", postgres_server.version, stdin: JSON.generate(configure_hash))
    end

    nap 5
  end

  label def update_superuser_password
    decr_update_superuser_password

    encrypted_password = DB.synchronize do |conn|
      # This uses PostgreSQL's PQencryptPasswordConn function, but it needs a connection, because
      # the encryption is made by PostgreSQL, not by control plane. We use our own control plane
      # database to do the encryption.
      conn.encrypt_password(resource.superuser_password, "postgres", "scram-sha-256")
    end
    commands = DB[<<SQL, encrypted_password:]
BEGIN;
SET LOCAL log_statement = 'none';
ALTER ROLE postgres WITH PASSWORD :encrypted_password;
COMMIT;
SQL
    postgres_server.run_query(commands)

    when_initial_provisioning_set? do
      hop_run_post_installation_script
    end

    hop_wait
  end

  label def run_post_installation_script
    case vm.sshable.d_check("post_installation_script")
    when "Succeeded"
      hop_wait
    when "Failed", "NotStarted"
      vm.sshable.d_run("post_installation_script", "sudo", "postgres/bin/post-installation-script")
    end

    nap 1
  end

  label def install_rhizome
    bud Prog::InstallRhizome, {"target_folder" => "postgres", "subject_id" => vm.id}
    hop_wait_install_rhizome
  end

  label def wait_install_rhizome
    reap(:run_migrations, nap: 5)
  end

  label def run_migrations
    hop_wait if postgres_server.read_replica? || !postgres_server.primary?

    case vm.sshable.d_check("migrate")
    when "Succeeded"
      vm.sshable.d_clean("migrate")
      hop_wait
    when "Failed", "NotStarted"
      vm.sshable.d_run("migrate", "sudo", "postgres/bin/migrate")
    end

    nap 5
  end

  label def wait_catch_up
    # The monitor starts running against servers that are not in the initial provisioning state.
    # So, we need to decrement the initial provisioning counter to avoid the monitor from
    # thinking that the server is still in the initial provisioning state. Only
    # after we can check if the lsn is caught up.
    decr_initial_provisioning

    hop_wait if unplanned_take_over_set? || force_take_over_set? || upgrade_failed_set?

    if catching_up_standby?
      when_configure_set? do
        decr_configure
        hop_configure
      end

      when_old_primary_blocked_set? do
        unblock_old_primary?
      end

      when_restart_set? do
        restart_or_recycle { finish_requested_restart } unless recycle_unavailable_server_set?
      end
    end

    finish_starting_postgres

    following = postgres_server.read_replica? || follows_primary?
    if following && postgres_server.lsn_caught_up
      delete_from_stack("previous_lsn", "previous_disk_usage")
      hop_wait if postgres_server.read_replica?

      primary_id = resource.representative_server.id
      resource.lock!
      nap 0 unless resource.representative_server.id == primary_id

      postgres_server.update(synchronization_status: "ready")

      resource.representative_server.incr_configure
      hop_wait_synchronization if resource.needs_sync_replication?
      hop_wait
    end

    start_stopped_postgres

    recycle_if_diverged(postgres_server) unless following

    if (current_lsn = postgres_server.last_known_lsn)
      if previous_lsn.nil? || postgres_server.lsn_diff(current_lsn, previous_lsn) > 0
        self.previous_lsn = current_lsn
        register_catch_up_deadline
      end
    else
      disk_usage = postgres_server.data_disk_usage
      if disk_usage > (previous_disk_usage || 0)
        self.previous_disk_usage = disk_usage
        register_catch_up_deadline
      end
    end
    nap(postgres_server.read_replica? ? 30 : 5)
  end

  def start_stopped_postgres
    return if recycle_unavailable_server_set? || !postgres_server.postgres_stopped?

    Clog.emit("Starting Postgres on a server that is not ready yet", {started_stopped_postgres: {resource_ubid: resource.ubid, server_ubid: postgres_server.ubid, label: strand.label}})
    self.starting_stopped_postgres = true
    nap 0
  end

  def finish_starting_postgres
    return if starting_stopped_postgres.nil? || recycle_unavailable_server_set?

    restart_or_recycle { nap 5 unless daemonized_restart }
    delete_from_stack("starting_stopped_postgres")
  end

  label def wait_synchronization
    hop_wait if unplanned_take_over_set? || force_take_over_set?

    register_deadline("wait", 5 * 60, message: "finish synchronization")

    if catching_up_standby?
      when_configure_set? do
        decr_configure
        hop_configure
      end
    end

    finish_starting_postgres

    query = DB["SELECT sync_state FROM pg_stat_replication WHERE application_name = :ubid", ubid: postgres_server.ubid]
    sync_state = begin
      resource.representative_server.run_query(query).chomp
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
      hop_wait
    end
    hop_wait if ["quorum", "sync"].include?(sync_state)

    if sync_state == "async"
      if postgres_server.synchronization_status != "ready"
        # wait for the standby to catch up and mark ready
        hop_wait_catch_up
      else
        # wait for the primary to reconfigure the standby to sync or quorum.
        nap 5
      end
    end

    start_stopped_postgres
    recycle_if_diverged(postgres_server) unless follows_primary?

    nap 30
  end

  label def wait_recovery_completion
    is_in_recovery = begin
      postgres_server.run_query("SELECT pg_is_in_recovery()").chomp == "t"
    rescue Sshable::SshError => ex
      nap 5 if ex.stderr.include?("Consistent recovery state has not been yet reached.")
      restart_ended_recovery if ex.stderr.include?("Is the server running")
      raise
    end

    nap 5 if recovery_ended_since && vm.sshable.d_check("postgres_restart") == "InProgress"

    if is_in_recovery
      pause_state, current_lsn = postgres_server.run_query("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()").split(",")
      if pause_state == "paused"
        postgres_server.run_query("SELECT pg_wal_replay_resume()")
        is_in_recovery = false
      # Extend the deadline while replay is advancing, so a long but healthy
      # recovery does not page. Mirrors wait_catch_up. The LSN is NULL until
      # consistency is reached.
      elsif !current_lsn.to_s.empty? && (previous_lsn.nil? || postgres_server.lsn_diff(current_lsn, previous_lsn) > 0)
        self.previous_lsn = current_lsn
        register_deadline("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish recovery")
      end
    end

    if !is_in_recovery
      if recovery_ended_since
        vm.sshable.d_clean("postgres_restart")
        vm.sshable.cmd("sudo rm -f :path", path: recovery_end_config_path)
        resolve_silent_archive_page
        delete_from_stack("recovery_ended_lsn", "recovery_ended_since", "archive_silent_since")
      end
      delete_from_stack("previous_lsn")
      postgres_server.switch_to_new_timeline
      decr_initial_provisioning
      incr_update_superuser_password
      hop_configure
    end

    nap 5
  end

  label def wait
    decr_initial_provisioning

    when_upgrade_failed_set? do
      postgres_server.stop_all_versions
      hop_wait_locked_out
    end

    when_unfence_set? do
      return_from_fence
    end

    when_fence_set? do
      hop_fence
    end

    when_lockout_set? do
      hop_lockout
    end

    when_unplanned_take_over_set? do
      register_deadline("backfill_wal_archive", 5 * 60, message: "finish preparing for unplanned take over")
      hop_prepare_for_unplanned_take_over
    end

    when_force_take_over_set? do
      if postgres_server.is_representative
        decr_force_take_over
      else
        register_deadline("backfill_wal_archive", 5 * 60, message: "finish preparing for forced take over")
        hop_prepare_for_unplanned_take_over
      end
    end

    when_planned_take_over_set? do
      register_deadline("backfill_wal_archive", 5 * 60, message: "finish preparing for planned take over")
      hop_prepare_for_planned_take_over
    end

    # Everything below may start Postgres, or needs it to run.
    nap 5 if resource.being_upgraded?(postgres_server)

    when_refresh_certificates_set? do
      hop_refresh_certificates
    end

    when_promote_read_replica_set? do
      decr_promote_read_replica
      register_deadline("wait", 10 * 60, message: "finish promoting read replica")
      postgres_server.switch_to_new_timeline
      hop_promote_read_replica
    end

    when_update_superuser_password_set? do
      hop_update_superuser_password
    end

    when_checkup_set? do
      unless restart_set? || available?
        register_deadline("wait", 5 * 60, message: "become available")
        hop_unavailable
      end

      decr_checkup
    end

    when_configure_set? do
      decr_configure
      hop_configure
    end

    when_restart_set? do
      register_deadline("complete_restart", 2 * 60, message: "finish restarting")
      finish_requested_restart
    end

    when_configure_metrics_set? do
      decr_configure_metrics
      register_deadline("wait", 3 * 60, message: "finish configuring metrics")
      hop_configure_metrics
    end

    when_configure_logs_set? do
      decr_configure_logs
      register_deadline("wait", 3 * 60, message: "finish configuring logs")
      hop_configure_logs
    end

    when_install_rhizome_set? do
      decr_install_rhizome
      register_deadline("wait", 10 * 60, message: "finish installing rhizome")
      hop_install_rhizome
    end

    when_refresh_walg_credentials_set? do
      decr_refresh_walg_credentials
      postgres_server.refresh_walg_credentials
    end

    when_configure_s3_new_timeline_set? do
      decr_configure_s3_new_timeline
      postgres_server.attach_s3_policy_if_needed
      postgres_server.refresh_walg_credentials
    end

    when_send_failover_notification_set? do
      resource.send_failover_notification(mode: take_over_mode)
      self.take_over_mode = nil
      decr_send_failover_notification
    end

    if postgres_server.read_replica? && resource.parent
      nap 60 if postgres_server.lsn_caught_up

      lsn = postgres_server.current_lsn
      previous_lsn = self.lsn
      # The first time we are behind the primary, so, we'll just record the info
      # and nap
      unless previous_lsn
        self.lsn = lsn
        nap 15 * 60
      end

      if postgres_server.lsn_diff(lsn, previous_lsn) > 0
        self.lsn = lsn
        # Even if it is lagging, it has applied new wal files, so, we should
        # give it a chance to catch up
        decr_recycle_lagging_read_replica
        nap 15 * 60
      else
        # It has not applied any new wal files while has been napping for the
        # last 15 minutes, so, there should be something wrong, we are recycling
        postgres_server.incr_recycle_lagging_read_replica unless postgres_server.recycle_lagging_read_replica_set?
      end
      nap 60
    end

    when_old_primary_blocked_set? do
      nap 5 unless unblock_old_primary?
    end

    if pending_synchronous_standby_ids
      nap 5 unless confirm_synchronous_standbys
    elsif synchronous_standbys_untracked?
      hop_configure
    end

    nap 6 * 60 * 60
  end

  def unblock_old_primary?
    return false if resource.ongoing_failover?

    postgres_server.unblock_old_primary
    true
  rescue Sshable::SshError
    incr_configure
    false
  rescue *Sshable::SSH_CONNECTION_ERRORS
    false
  end

  def restart_or_recycle
    recycle_if_diverged(postgres_server) if !postgres_server.read_replica? && postgres_server.postgres_stopped?
    nap 0 if postgres_server.recycle_unavailable_server_set?(cached: false)

    yield
  end

  def finish_requested_restart
    # Hold off restarting until applying the new config keeps every
    # restart-sensitive parameter (max_connections etc.) >= its upstream and
    # <= its downstream running values. This orders the restart wave correctly
    # (primary-first on decreases, standby-first on increases) and avoids
    # standbys/replicas getting stuck in recovery.
    nap 5 unless postgres_server.restart_sensitive_params_safe?

    if daemonized_restart
      decr_restart
      unregister_deadline("complete_restart")
    end
    nap 1
  end

  label def unavailable
    when_lockout_set? do
      self.lockout_abandonable = true
      hop_lockout
    end

    nap 1 if postgres_server.is_representative && (resource.ongoing_failover? || postgres_server.trigger_failover(mode: "unplanned"))

    if available?
      decr_checkup
      decr_recycle_unavailable_server
      resource.resolve_failover_blocked_page if postgres_server.is_representative
      hop_wait
    end

    postgres_server.incr_recycle_unavailable_server unless postgres_server.recycle_unavailable_server_set?

    daemonized_restart
    nap 5
  end

  label def fence
    decr_fence

    when_lockout_set? do
      hop_lockout
    end

    when_unfence_set? do
      leave_if_down { vm.sshable.cmd("sudo systemctl start postgres-metrics.timer") }
      decr_unfence
      incr_configure
      hop_wait
    end

    # Use multiple checkpoints so the final shutdown checkpoint is
    # brief.
    #
    # The mechanism is to progressively reduce dirty buffers. The
    # first `CHECKPOINT` may take a long time, during which more
    # buffers become dirty. The next CHECKPOINT runs faster: even with
    # a "long" first CHECKPOINT, the number of dirty buffers generated
    # in the interim will be far fewer.
    #
    # By the third checkpoint, runtime is usually 1-2
    # seconds. Shutdown then proceeds with only a short final
    # checkpoint.
    #
    # Closely spaced checkpoints make UPDATEs more expensive due to
    # full-page write amplification. After each checkpoint, the first
    # change to a page requires writing a full 8KB copy instead of a
    # smaller incremental WAL record. This short-term slowdown (a few
    # minutes at worst) and increased WAL volume are accepted in order
    # to avoid stopping all workloads for a long shutdown checkpoint.
    leave_if_down do
      postgres_server.run_query("CHECKPOINT; CHECKPOINT; CHECKPOINT;")
      postgres_server.vm.sshable.cmd("sudo postgres/bin/lockout :version", version:)
      postgres_server.vm.sshable.cmd("sudo systemctl stop postgres-metrics.timer")
    end

    hop_wait_fence_stop
  end

  label def wait_fence_stop
    when_lockout_set? do
      hop_lockout
    end

    case leave_if_down { vm.sshable.d_check("stop_postgres") }
    when "Succeeded"
      postgres_server.set_autostart(false)
      vm.sshable.d_clean("stop_postgres")
      hop_wait_in_fence
    when "Failed"
      vm.sshable.d_clean("stop_postgres")
      begin
        vm.sshable.cmd("sudo pg_ctlcluster :version main status", version:)
      rescue Sshable::SshError => ex
        # exit_code = 3 => Postgres already stopped. proceed to the next step.
        raise unless ex.exit_code == 3 || ex.stderr.include?("Cluster is disabled")
        postgres_server.set_autostart(false)
        hop_wait_in_fence
      end
    when "NotStarted"
      vm.sshable.d_run("stop_postgres", "sudo", "pg_ctlcluster", version, "main", "stop", "-m", "fast")
    end

    nap 5
  end

  label def wait_in_fence
    look_after_successor if retired_set? && resource

    when_lockout_set? do
      self.locked_out = true
      self.lockout_succeeded = true
      self.fenced_by = "pg_stop"
      hop_wait_locked_out
    end

    when_unfence_set? do
      return_from_fence
      postgres_server.incr_restart
      hop_wait
    end

    nap 60
  end

  label def prepare_for_unplanned_take_over
    decr_unplanned_take_over
    self.take_over_mode = "unplanned"

    representative_server = resource.representative_server
    representative_server.incr_lockout unless representative_server.strand.label == "wait_locked_out"

    hop_wait_representative_lockout
  end

  label def wait_representative_lockout
    representative_server = resource.representative_server
    if representative_server.strand.label == "wait_locked_out"
      cut_off_from_primary(representative_server) unless representative_server.fenced?
      commit_take_over if force_take_over_set? || postgres_server.read_replica?
      hop_verify_take_over
    end
    abandon_take_over if representative_server.lockout_called_off?

    nap 1
  end

  label def verify_take_over
    commit_take_over if force_take_over_set?
    leave_take_over if rival_taking_over

    old_primary = resource.representative_server
    hop_wait_representative_lockout unless old_primary.strand.label == "wait_locked_out"

    sync = old_primary.synchronous_commits_provable?
    siblings = resource.servers.reject { it.is_representative || it.id == postgres_server.id }
    observed = siblings.select { sync ? old_primary.synchronous_standby_ids.include?(it.id) : can_hand_over_to?(it) }
    commit_take_over if observed.empty? && !sync

    positions = [postgres_server, *observed].to_h { [it.id, it.wal_position] }.compact
    resource.lock!
    old_primary.add_fenced_standby_lsns(positions) if old_primary.fenced?
    lsns = old_primary.fenced_standby_lsns.to_h.merge(positions)

    leader = [postgres_server, *siblings.select { can_hand_over_to?(it) }]
      .select { lsns[it.id] }
      .max_by { [it.lsn2int(lsns[it.id]), (it.id == postgres_server.id) ? 1 : 0] }

    if sync && (reason = old_primary.unproven_take_over_reason(leader, lsns))
      resource.page_failover_blocked("#{reason}, set force_take_over on #{postgres_server.ubid} to promote it with what it has")
      self.take_over_blocked_since ||= Time.now.to_i
      leave_take_over if Time.now.to_i - take_over_blocked_since > TAKE_OVER_PATIENCE
      nap 2
    end

    hand_over_to(leader) if leader && leader.id != postgres_server.id
    commit_take_over
  end

  TAKE_OVER_PATIENCE = 60

  def can_hand_over_to?(server)
    server.can_take_over_unplanned? && !server.destroy_set? && server.image_family == postgres_server.image_family && server.version == postgres_server.version
  end

  def rival_taking_over
    resource.committed_take_over_servers_dataset.exclude(id: postgres_server.id).first
  end

  def forced_sibling
    resource.servers.find { !it.is_representative && it.id != postgres_server.id && it.force_take_over_set?(cached: false) }
  end

  def commit_take_over
    old_primary = resource.representative_server
    resource.lock!
    leave_take_over unless old_primary.this.get(:is_representative)
    if (rival = rival_taking_over)
      leave_take_over unless force_take_over_set?

      resource.page_failover_blocked("#{postgres_server.ubid} is forced to take over, but has to wait for #{rival.ubid}, which is taking over already, to succeed or to be given up")
      nap 1
    end
    hop_wait_representative_lockout unless ["wait_in_fence", "wait_locked_out"].include?(old_primary.strand.this.get(:label))

    decr_force_take_over
    delete_from_stack("take_over_blocked_since")
    resource.resolve_failover_blocked_page
    hop_return_to_recovery if returning
    hop_prepare_taking_over
  end

  def hand_over_to(standby)
    Clog.emit("Handing the take over to a standby that is ahead", {take_over_handed_over: {resource_ubid: resource.ubid, from: postgres_server.ubid, to: standby.ubid}})
    standby.incr_unplanned_take_over
    leave_take_over
  end

  def cut_off_from_primary(old_primary)
    resource.servers.each do
      next if it.id == postgres_server.id || !old_primary.synchronous_standby_ids&.include?(it.id)

      it.follow_new_primary(old_primary:, new_primary: postgres_server)
    end
  end

  def abandon_take_over
    Clog.emit("Postgres take over called off, because the primary answers again", {take_over_called_off: {resource_ubid: resource.ubid, primary_ubid: resource.representative_server.ubid, standby_ubid: postgres_server.ubid}})
    resource.resolve_failover_blocked_page
    leave_take_over
  end

  def leave_take_over
    decr_force_take_over
    retire_again if returning
    clear_take_over
    hop_wait_catch_up if catching_up_standby?
    hop_wait
  end

  def clear_take_over
    delete_from_stack("take_over_mode", "take_over_blocked_since", "promote_failing_since", "promote_requested", "take_over_failed", "returning")
    decr_switch_timeline_on_promote
    decr_hold_lockout
    unregister_deadline("backfill_wal_archive")
  end

  label def lockout
    decr_lockout
    decr_unfence
    self.locked_out = true

    resource.lockout_mechanisms.each do |mechanism|
      bud Prog::Postgres::PostgresLockout, {"mechanism" => mechanism, "abandonable" => lockout_abandonable}
    end

    hop_wait_lockout_attempt
  end

  HARD_LOCKOUT_MECHANISMS = %w[pg_stop host_routing detach_nic delete_nic].freeze

  INTERFACE_REMOVAL_MECHANISMS = %w[detach_nic delete_nic].freeze

  def note_removed_interface(exitval)
    self.interface_removed = true if exitval["outcome"] == Prog::Postgres::PostgresLockout::FENCED && INTERFACE_REMOVAL_MECHANISMS.include?(exitval["mechanism"])
  end

  label def wait_lockout_attempt
    reaper = lambda do |child|
      note_removed_interface(child.exitval)
      case child.exitval["outcome"]
      when Prog::Postgres::PostgresLockout::FENCED
        if HARD_LOCKOUT_MECHANISMS.include?(child.exitval["mechanism"])
          self.lockout_succeeded = true
          self.fenced_by ||= child.exitval["mechanism"]
        end
      when Prog::Postgres::PostgresLockout::AVAILABLE
        self.found_available = true
      end
    end

    reap(fallthrough: true, reaper:, prog: "Postgres::PostgresLockout")
    hop_wait_locked_out if lockout_succeeded

    if strand.children_dataset.where(prog: "Postgres::PostgresLockout").empty?
      hop_wait_locked_out unless found_available
      call_off_lockout
    end

    nap 0.5
  end

  def call_off_lockout
    begin
      postgres_server.set_autostart(true)
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to call off the lockout", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      delete_from_stack("found_available")
      hop_lockout
    end

    Clog.emit("Postgres lockout called off, because the primary answers again", {lockout_called_off: {resource_ubid: resource.ubid, server_ubid: postgres_server.ubid}})
    leave_lockout
  end

  def leave_lockout
    decr_lockout
    decr_fence
    decr_recycle_unavailable_server
    postgres_server.update(synchronization_status: "ready")
    returning_ids = resource.servers.reject { it.id == postgres_server.id || it.destroy_set? || it.destroying_set? }.map(&:id)
    postgres_server.filter_fenced_standby_lsns { !returning_ids.include?(it) }
    delete_from_stack("locked_out", "lockout_succeeded", "fenced_by", "lockout_abandonable", "found_available", "interface_removed")
    postgres_server.incr_configure
    hop_wait
  end

  label def wait_locked_out
    if take_over_failed
      postgres_server.update(synchronization_status: "catching_up")
      postgres_server.incr_recycle_unavailable_server
      clear_take_over
    end
    look_after_successor if retired_set? && resource
    nap 24 * 60 * 60 unless postgres_server.is_representative

    decr_lockout
    reap(fallthrough: true, reaper: ->(child) { note_removed_interface(child.exitval) }, prog: "Postgres::PostgresLockout")
    unless resource.ongoing_failover?
      return_to_service if force_take_over_set?
      unless postgres_server.trigger_failover(mode: "unplanned")
        return_to_service if !interface_removed && postgres_server.lockout_reversible?
        resource.page_failover_blocked("#{postgres_server.ubid} is locked out, and no standby can take over")
      end
    end

    nap 10
  end

  UNPLACED_STANDBY_PATIENCE = 5 * 60

  def look_after_successor
    when_force_take_over_set? { prepare_return }
    nap 5 if resource.destroy_set? || resource.destroying_set?

    unregister_deadline(deadline_target) if deadline_target

    if resource.fully_replicated? || holding_up_replacement?
      incr_destroy
      nap 0
    end

    if strand.label == "wait_locked_out" && !lockout_succeeded
      reap(fallthrough: true, prog: "Postgres::PostgresLockout")
      nap 5 unless strand.children_dataset.where(prog: "Postgres::PostgresLockout").empty?
      hop_lockout
    end

    if vm.vm_host && locked_out && fenced_by != "pg_stop" && !retired_vm_stopped
      vm.decr_start
      vm.incr_stop
      self.retired_vm_stopped = true
    end

    nap 5
  end

  def holding_up_replacement?
    resource.servers.any? { it.vm.vm_host_id.nil? && it.vm.waiting_for_capacity_set? && it.created_at < Time.now - UNPLACED_STANDBY_PATIENCE }
  end

  def prepare_return
    decr_retired
    decr_unfence
    self.returning = "stopped"
    delete_from_stack("return_failed")
    register_deadline("backfill_wal_archive", 10 * 60, message: "finish returning to service")
    hop_prepare_for_unplanned_take_over
  end

  def retire_again
    clear_take_over
    incr_retired
    hop_wait_locked_out if locked_out && lockout_succeeded
    lock_out_again
  end

  label def return_to_recovery
    if retired_vm_stopped
      vm.incr_start
      delete_from_stack("retired_vm_stopped")
    end

    begin
      if vm.vm_host && returning == "stopped"
        postgres_server.close_client_ports
        postgres_server.restore_host_link
      end
      follow_no_newer_timeline
      delete_from_stack("return_failing_since")
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to return a retired Postgres server to recovery", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      self.return_failing_since ||= Time.now.to_i
      give_up_return if Time.now.to_i - return_failing_since > RETURN_PATIENCE
    end

    nap 2
  end

  RETURN_PATIENCE = 3 * 60

  def give_up_return
    self.return_failed = true
    delete_from_stack("return_failing_since", "lockout_succeeded", "fenced_by")
    leave_take_over
  end

  def follow_no_newer_timeline
    if returning == "starting"
      case vm.sshable.d_check("configure_postgres")
      when "InProgress"
        return
      when "Failed", "NotStarted"
        start_in_recovery
        return
      end

      unless postgres_server.wal_position
        daemonized_restart if postgres_server.postgres_stopped?
        return
      end

      postgres_server.open_client_ports if vm.vm_host
      vm.sshable.d_clean("configure_postgres")
      self.returning = "recovered"
      hop_prepare_taking_over
    end

    unless postgres_server.postgres_stopped?
      vm.sshable.d_run("stop_postgres", "sudo", "pg_ctlcluster", version, "main", "stop", "-m", "fast") unless vm.sshable.d_check("stop_postgres") == "InProgress"
      return
    end

    ["stop_postgres", "configure_postgres", "promote_postgres"].each { vm.sshable.d_clean(it) }
    postgres_server.update(synchronous_standby_ids: nil, fenced_standby_lsns: nil, physical_slot_ready_id: nil)
    delete_from_stack("locked_out", "lockout_succeeded", "fenced_by", "lockout_abandonable")
    decr_lockout
    decr_fence
    decr_checkup
    self.returning = "starting"
    nap 0
  end

  def start_in_recovery
    vm.sshable.cmd("sudo -u postgres touch /dat/:version/data/standby.signal", version:)
    postgres_server.set_autostart(true)
    configure_hash = postgres_server.configure_hash
    configure_hash[:configs][:recovery_target_timeline] = "current"
    vm.sshable.d_run("configure_postgres", "sudo", "postgres/bin/configure", version, stdin: JSON.generate(configure_hash))
  end

  def return_to_service
    nap 1 unless strand.children_dataset.where(prog: "Postgres::PostgresLockout").empty?

    begin
      postgres_server.undo_lockout
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to undo the lockout", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      self.lockout_abandonable = true
      lock_out_again
    end

    resource.lock!
    lock_out_again unless postgres_server.this.get(:is_representative) && resource.committed_take_over_servers_dataset.empty?

    Clog.emit("Returned a locked out Postgres primary to service", {returned_to_service: {resource_ubid: resource.ubid, server_ubid: postgres_server.ubid, forced: force_take_over_set?}})
    decr_force_take_over
    postgres_server.incr_restart
    resource.resolve_failover_blocked_page
    leave_lockout
  end

  def lock_out_again
    delete_from_stack("lockout_succeeded", "fenced_by", "found_available")
    hop_lockout
  end

  label def prepare_for_planned_take_over
    decr_planned_take_over
    self.take_over_mode = "planned"

    resource.representative_server.incr_fence
    hop_wait_fencing_of_old_primary
  end

  label def wait_fencing_of_old_primary
    representative_server = resource.representative_server
    hop_verify_planned_take_over if representative_server.strand.label == "wait_in_fence"

    abort_planned_take_over("#{representative_server.ubid} became unavailable") if representative_server.strand.label == "unavailable"
    abort_planned_take_over("#{representative_server.ubid} was not fenced in time") if deadline_at && Time.now > Time.new(deadline_at.to_s)

    nap 1
  end

  VERIFICATION_PATIENCE = 15

  label def verify_planned_take_over
    commit_take_over if postgres_server.read_replica? || postgres_server.version != resource.version

    complete, reason = postgres_server.received_all_wal?(resource.representative_server)
    commit_take_over if complete
    self.take_over_blocked_since ||= Time.now.to_i
    abort_planned_take_over(reason) if complete == false || Time.now.to_i - take_over_blocked_since > VERIFICATION_PATIENCE

    nap 1
  end

  def abort_planned_take_over(reason)
    old_primary = resource.representative_server
    Clog.emit("Planned Postgres failover aborted", {planned_failover_aborted: {resource_ubid: resource.ubid, primary_ubid: old_primary.ubid, standby_ubid: postgres_server.ubid, reason:}})
    resource.page_planned_failover_aborted(reason)
    old_primary.incr_unfence
    leave_take_over
  end

  label def promote_read_replica
    case vm.sshable.d_check("promote_postgres")
    when "Succeeded"
      vm.sshable.d_clean("promote_postgres")
      resource.server_incr("configure", "configure_metrics", "configure_logs")
      hop_configure
    when "NotStarted", "Failed"
      vm.sshable.d_run("promote_postgres", "sudo", "postgres/bin/promote", postgres_server.version)
    end

    nap 5
  end

  # Pre-promote step, run once after the old primary is fenced/locked-out and before
  # pg_promote. Allows forks to override pre-promote behavior.
  label def prepare_taking_over
    begin
      postgres_server.resume_archive if postgres_server.old_primary_blocked_set?
      vm.sshable.cmd("sudo postgres/bin/lockout :version", version:) if postgres_server.hold_lockout_set?
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to prepare a standby for its promotion", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      retry_take_over
    end

    hop_taking_over
  end

  label def taking_over
    if postgres_server.read_replica?
      resource.resolve_planned_failover_aborted_page
      resource.representative_server.update(is_representative: false)
      postgres_server.reload.update(is_representative: true, synchronization_status: "ready")
      resource.server_incr("configure_metrics", "configure_logs")
      resource.incr_refresh_dns_record
      resource.reconcile_private_link_service
      hop_configure
    end

    case check_promote
    when "Succeeded"
      resource.lock!
      delete_from_stack("promote_failing_since", "promote_requested")
      resource.resolve_failover_blocked_page
      resource.resolve_planned_failover_aborted_page
      upgraded = postgres_server.version != resource.version
      retire_replaced_servers(keep: !upgraded && !switch_timeline_on_promote_set?)
      resource.representative_server.update(is_representative: false, timeline_access: "fetch")
      postgres_server.update(timeline_access: "push", is_representative: true, synchronization_status: "ready")
      resource.incr_refresh_dns_record
      resource.reconcile_private_link_service
      resource.server_incr("configure", "configure_metrics", "configure_logs")
      resource.servers(reload: true).reject(&:primary?).each { it.update(synchronization_status: "catching_up", physical_slot_ready_id: nil) }
      if returning
        resource.servers.each { it.incr_restart unless it.id == postgres_server.id || it.retired_set? || it.destroy_set? }
        postgres_server.timeline.incr_take_backup_for_converge
        delete_from_stack("returning")
      end
      resource.servers.each(&:decr_force_take_over)
      postgres_server.incr_send_failover_notification
      # An in-place upgrade already cancelled its backup before pg_upgrade.
      hop_cancel_ongoing_backup unless upgraded

      register_deadline("wait", 10 * 60, message: "finish taking over")
      hop_finalize_taking_over
    when "NotStarted"
      start_promote
      nap 0
    when "Failed"
      retry_take_over { start_promote }
    when "Unreachable"
      retry_take_over(reachable: false)
    end

    nap 5
  end

  def retire_replaced_servers(keep:)
    old_primary = resource.representative_server
    keep &&= old_primary.can_be_kept?

    resource.servers.each { it.incr_destroy if it.retired_set? && it.id != old_primary.id }
    if keep
      old_primary.incr_retired
    else
      old_primary.incr_destroy
    end
  end

  def check_promote
    vm.sshable.d_check("promote_postgres")
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to check the promotion", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
    "Unreachable"
  end

  def start_promote
    unless promote_requested
      self.promote_requested = true
      resource.representative_server.update(synchronization_status: "catching_up")
      nap 0
    end

    begin
      vm.sshable.d_run("promote_postgres", "sudo", "postgres/bin/promote", postgres_server.version)
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("Failed to start the promotion", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      nap 2
    end
  end

  def retry_take_over(reachable: true)
    self.promote_failing_since ||= Time.now.to_i
    old_primary = resource.representative_server
    forced = old_primary.force_take_over_set?(cached: false) || forced_sibling
    give_up_take_over(old_primary, forced:, reachable:) if (forced || Time.now.to_i - promote_failing_since > TAKE_OVER_PATIENCE) && postgres_server.version == old_primary.version

    yield if block_given?
    nap 2
  end

  def give_up_take_over(old_primary, forced:, reachable:)
    return if reachable && answers_queries?

    if promote_requested && reachable && postgres_server.stopped_in_recovery?
      delete_from_stack("promote_requested")
      old_primary.update(synchronization_status: "ready")
    end

    unless forced || old_primary.failover_target || old_primary.lockout_reversible?
      hint = "set force_take_over on #{old_primary.ubid} to go back to it if #{postgres_server.ubid} is certainly down and its commits can be lost" if old_primary.superseded?
      resource.page_failover_blocked(["#{postgres_server.ubid} cannot be promoted, and there is no other server to use", hint].compact.join(", "))
      daemonized_restart if reachable && postgres_server.postgres_stopped?
      return
    end

    Clog.emit("Giving up on a standby that cannot be promoted", {take_over_failed: {resource_ubid: resource.ubid, standby_ubid: postgres_server.ubid, may_have_been_promoted: !!promote_requested}})
    old_primary.incr_lockout if old_primary.strand.label == "wait_in_fence"
    self.take_over_failed = true
    hop_lockout
  end

  def answers_queries?
    postgres_server.run_query("SELECT 1", statement_timeout: 2, timeout: 3)
    true
  rescue Sshable::SshError, Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS
    false
  end

  # Before the backfill, so a backup that cannot finish does not compete with it.
  label def cancel_ongoing_backup
    postgres_server.timeline.cancel_ongoing_backup
    hop_backfill_wal_archive
  end

  label def backfill_wal_archive
    register_deadline("wait", 10 * 60, message: "finish backfilling WAL archive")
    hop_finalize_taking_over if postgres_server.timeline.blob_storage.nil?

    case vm.sshable.d_check("backfill_wal_archive")
    when "Succeeded"
      vm.sshable.d_clean("backfill_wal_archive")
      hop_finalize_taking_over
    when "Failed"
      Prog::PageNexus.assemble("#{postgres_server.ubid} WAL archive backfill after failover failed",
        ["PGWalArchiveBackfillFailed", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning")
      vm.sshable.d_clean("backfill_wal_archive")
      hop_finalize_taking_over
    when "NotStarted"
      vm.sshable.d_run("backfill_wal_archive", "sudo", "postgres/bin/backfill-wal-archive", postgres_server.version)
    end

    nap 5
  end

  # Post-promote finalization, run once after a successful promote.
  # Allows forks to override post-promote behavior.
  label def finalize_taking_over
    if postgres_server.switch_timeline_on_promote_set?
      postgres_server.decr_switch_timeline_on_promote
      postgres_server.switch_to_new_timeline(parent_id: nil)
    end

    hop_configure
  end

  label def destroy
    unless left_synchronous_standbys?
      register_deadline("destroy_vm_and_pg", 10 * 60, message: "leave the synchronous standbys")
      nap 5
    end

    decr_destroy
    vm.incr_stop if vm.vm_host && locked_out && fenced_by != "pg_stop"
    Semaphore.incr(strand.children_dataset.exclude(prog: "Postgres::PostgresServerNexus").select(:id), "destroy")
    hop_wait_children_destroy
  end

  LEAVE_PATIENCE = 2 * 60

  def left_synchronous_standbys?
    return true if resource.nil? || resource.destroy_set? || resource.destroying_set?

    primaries = resource.servers.select {
      it.id != postgres_server.id && it.synchronous_standby_ids&.include?(postgres_server.id) &&
        !it.fenced_standby_lsns.to_h.key?(postgres_server.id) && !it.destroy_set? && !it.destroying_set?
    }
    lsns = primaries.map { [it, postgres_server.follow_new_primary(old_primary: it, new_primary: postgres_server) && postgres_server.wal_position] }
    if lsns.all?(&:last)
      lsns.each { |primary, lsn| primary.add_fenced_standby_lsns({postgres_server.id => lsn}) }
      return true
    end

    self.leaving_since ||= Time.now.to_i
    Time.now.to_i - leaving_since > LEAVE_PATIENCE && resource.representative_server.strand.label != "unavailable" && !resource.ongoing_failover?
  end

  label def wait_children_destroy
    reap(:destroy_vm_and_pg, nap: 30)
  end

  label def destroy_vm_and_pg
    # Best-effort: capture kernel logs before destroying the VM.
    # This preserves OOM kill evidence that otelcol may not have shipped.
    begin
      dmesg = vm.sshable.cmd("sudo dmesg --time-format iso | tail -200", timeout: 10, log: false)
      Clog.emit("dmesg before destroy", {dmesg_capture: {server: postgres_server.ubid, output: dmesg}})
    rescue *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError
      nil
    end

    postgres_server.detach_s3_policy(postgres_server.timeline)
    vm.incr_destroy
    # Resolve every page about the server so none orphans after it is gone.
    Page.incr_resolve(Page.active.for_resource(postgres_server.id).select(:id))
    representative_server = resource&.representative_server
    postgres_server.destroy
    representative_server&.incr_configure
    resource&.remove_unneeded_internal_ssh_rules

    pop "postgres server is deleted"
  end

  RECOVERY_WAL_WAIT_SECONDS = 10 * 60
  RECOVERY_ENDED_EARLY = "recovery ended before configured recovery target was reached"
  RECOVERY_NOT_CONSISTENT = [
    "WAL ends before end of online backup",
    "WAL ends before consistent recovery point",
    "requested recovery stop point is before consistent recovery point",
    "could not locate required checkpoint record",
    "could not find redo location",
  ].freeze
  RECOVERY_ERROR_RE = Regexp.union(RECOVERY_ENDED_EARLY, *RECOVERY_NOT_CONSISTENT)

  def restart_ended_recovery
    begin
      vm.sshable.cmd("sudo pg_ctlcluster :version main status", version:)
      return
    rescue Sshable::SshError => ex
      raise unless ex.exit_code == 3
    end

    case vm.sshable.d_check("postgres_restart")
    when "InProgress"
      nap 5
    when "Succeeded", "Failed"
      vm.sshable.d_clean("postgres_restart")
    end

    log = recovery_log
    return unless (error = log.scan(RECOVERY_ERROR_RE).last)

    ended_lsn = log.scan(/redo done at (\h+\/\h+)/).last&.first
    archive_answers = archive_answers?(log.scan(/restored log file "(\h{24})" from archive/).last&.first)
    if recovery_ended_since.nil? || ended_lsn != recovery_ended_lsn || !archive_answers
      self.recovery_ended_lsn = ended_lsn
      self.recovery_ended_since = Time.now.to_i
    end

    retry_in = 30
    if !archive_answers
      self.archive_silent_since ||= Time.now.to_i
      if Time.now.to_i - archive_silent_since >= RECOVERY_WAL_WAIT_SECONDS
        Prog::PageNexus.assemble("#{postgres_server.ubid} cannot read the WAL archive it is restored from",
          ["PGRestoreArchiveSilent", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, extra_data: {restore_target: resource.restore_target, ended_lsn:})
      end
    elsif archive_silent_since
      resolve_silent_archive_page
      delete_from_stack("archive_silent_since")
    end

    if Time.now.to_i - recovery_ended_since >= RECOVERY_WAL_WAIT_SECONDS
      extra_data = {
        restore_target: resource.restore_target,
        recovery_error: error,
        ended_lsn:,
        last_transaction_at: log.scan(/last completed transaction was at log time (.+)$/).last&.first,
      }
      if error == RECOVERY_ENDED_EARLY && ended_lsn
        Prog::PageNexus.assemble("#{postgres_server.ubid} restored to the end of the WAL archive, short of the restore target",
          ["PGRestoreEndedEarly", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning", extra_data:)
        vm.sshable.write_file(recovery_end_config_path, "recovery_target_time = ''\nrecovery_target_lsn = '#{ended_lsn}'\n")
      else
        Prog::PageNexus.assemble("#{postgres_server.ubid} cannot be restored, WAL is missing from the archive",
          ["PGRestoreFailed", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, extra_data:)
        retry_in = 60 * 60
      end
    end

    vm.sshable.d_run("postgres_restart", "sudo", "postgres/bin/restart", version)
    nap retry_in
  end

  def recovery_log
    vm.sshable.cmd("sudo find /dat/:version/data/pg_log/ -name 'postgresql-*.log' -printf '%T@ %p\\n' | sort -n | tail -n 1 | cut -d ' ' -f 2 | xargs -r sudo tail -n 200", version:)
  end

  def stopped_at_end_of_recovery?
    return false unless initial_provisioning_set?
    return false if postgres_server.primary? || postgres_server.standby? || postgres_server.read_replica?

    postgres_server.postgres_stopped? && recovery_log.match?(RECOVERY_ERROR_RE)
  end

  def archive_answers?(last_restored_segment)
    return postgres_server.walg_credentials_ready? unless last_restored_segment

    number = last_restored_segment[8, 8].hex * 256 + last_restored_segment[16, 8].hex + 1
    segment = last_restored_segment[0, 8] + format("%08X%08X", *number.divmod(256))
    path = "/tmp/next-wal-#{segment}"
    begin
      vm.sshable.cmd("sudo -u postgres wal-g wal-fetch :segment :path --config /etc/postgresql/wal-g.env 2>&1 && sudo rm -f :path", segment:, path:)
      true
    rescue Sshable::SshError => ex
      ex.stdout.include?("Archive '#{segment}' does not exist")
    end
  end

  def resolve_silent_archive_page
    Page.from_tag_parts("PGRestoreArchiveSilent", postgres_server.id)&.incr_resolve
  end

  def recovery_end_config_path
    "/etc/postgresql/#{version}/main/conf.d/200-recovery-end.conf"
  end

  # Only these return to wait_catch_up after configure.
  def catching_up_standby?
    postgres_server.standby? && postgres_server.synchronization_status != "ready"
  end

  def follows_primary?
    return true unless postgres_server.timeline.blob_storage

    primary = resource.representative_server
    begin
      following = primary.streaming_to?(postgres_server)
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
      return streamed_from_id == primary.id
    end

    self.streamed_from_id = primary.id if following && streamed_from_id != primary.id
    following
  end

  def recycle_if_diverged(standby)
    return if standby.recycle_unavailable_server_set?
    return unless standby.diverged_from?(resource.representative_server)

    Clog.emit("Recycling a standby that has diverged from the primary", {diverged_standby: {resource_ubid: resource.ubid, primary_ubid: resource.representative_server.ubid, standby_ubid: standby.ubid}})
    standby.update(synchronization_status: "catching_up")
    standby.incr_recycle_unavailable_server
    resource.representative_server.incr_configure
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to check whether a standby has diverged", Util.exception_to_hash(ex, into: {postgres_server_id: standby.id}))
  end

  def track_synchronous_standbys
    return false unless postgres_server.is_representative && postgres_server.primary?

    ids = postgres_server.tracked_synchronous_standbys.map(&:id).sort
    current_ids = postgres_server.synchronous_standby_ids
    ids_during_change = (current_ids.to_a | ids).sort if current_ids && !ids.empty?
    pending_ids = ids unless ids.empty? || ids == ids_during_change

    changed = ids_during_change != current_ids&.sort || pending_ids != pending_synchronous_standby_ids
    if changed
      postgres_server.update(synchronous_standby_ids: ids_during_change && Sequel.pg_array(ids_during_change, :uuid))
      self.pending_synchronous_standby_ids = pending_ids
      self.pending_synchronous_lsn = nil
    end
    changed
  end

  def confirm_synchronous_standbys
    self.pending_synchronous_lsn ||= postgres_server.run_query("SELECT pg_current_wal_lsn()")
    return false unless postgres_server.synchronous_standby_flushed?(pending_synchronous_standby_ids, pending_synchronous_lsn)

    postgres_server.update(synchronous_standby_ids: Sequel.pg_array(pending_synchronous_standby_ids, :uuid))
    postgres_server.filter_fenced_standby_lsns { pending_synchronous_standby_ids.include?(it) }
    delete_from_stack("pending_synchronous_standby_ids", "pending_synchronous_lsn")
    true
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Failed to confirm synchronous standbys", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
    false
  end

  def synchronous_standbys_untracked?
    postgres_server.is_representative && postgres_server.synchronous_standby_ids.nil? && postgres_server.tracked_synchronous_standbys.any?
  end

  CATCH_UP_DISK_PAGE_PERCENT = 95

  def register_catch_up_deadline
    disk_usage_percent = resource.representative_server.observed_disk_usage_percent
    if disk_usage_percent&.>=(CATCH_UP_DISK_PAGE_PERCENT)
      register_deadline("wait", 10 * 60, allow_extension: 2 * 60 * 60, message: "finish catching up (representative server disk #{disk_usage_percent}% full)")
    else
      register_deadline("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish catching up")
    end
  end

  def available?
    vm.sshable.invalidate_cache_entry

    # Don't declare unavailability if we are upgrading.
    return true if resource.version != resource.target_version && postgres_server == resource.upgrade_candidate_server

    begin
      postgres_server.run_query("SELECT 1")
      return true
    rescue Sshable::SshError => ex
      return false if ex.stderr&.match?(/failed: (No such file or directory|Connection refused)/)
      starting = ex.stderr&.match?(/the database system is (starting up|in recovery mode|not yet accepting connections)/)
    rescue
      nil
    end
    # Do not declare unavailability if Postgres is in crash recovery.
    # Check if log file was modified recently and last 50 lines contain recovery messages.
    begin
      log_lines = vm.sshable.cmd("sudo find /dat/:version/data/pg_log/ -name 'postgresql-*.log' -mmin -5 -printf '%T@ %p\\n' | sort -n | cut -d ' ' -f 2 | xargs -r sudo tail -q -n 50 | grep -e 'redo in progress' -e 'Consistent recovery state has not been yet reached' -e 'database system is ready to accept' -e 'terminating any other active server processes' -e 'database system .*was interrupted'", version:).lines
      recovery_seen = log_lines.any? { it.match?(/redo in progress|Consistent recovery state has not been yet reached/) }
      return true if recovery_seen && (starting || !log_lines.last.include?("database system is ready to accept"))
    rescue
      nil
    end

    false
  end

  def postgres_exporter_queries_yaml
    File.read("config/postgres_exporter_queries.yml")
  end

  def version
    postgres_server.version
  end

  def daemonized_restart
    case vm.sshable.d_check("postgres_restart")
    when "Succeeded"
      vm.sshable.d_clean("postgres_restart")
      return true
    when "Failed", "NotStarted"
      vm.sshable.d_run("postgres_restart", "sudo", "postgres/bin/restart", postgres_server.version)
    end

    false
  rescue *Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("Postgres restart failed", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
    false
  end

  # Composes /etc/pg-metering/config.json from provider_ip_range rows
  # (populated by Prog::LocationNexus) and installs the rhizome nftables
  # render + node_exporter textfile export as systemd units.
  NETWORK_METERING_CONFIG_PATH = "/etc/pg-metering/config.json"

  INTERNAL_CIDRS = {
    "v4" => %w[10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16].freeze,
    "v6" => %w[fc00::/7 fe80::/10].freeze,
  }.freeze

  EMPTY_CIDRS = {"v4" => [].freeze, "v6" => [].freeze}.freeze

  METERED_PROVIDERS = %w[aws gcp].freeze

  def install_network_metering(provider)
    return unless Config.pg_network_metering_enabled
    return unless METERED_PROVIDERS.include?(provider)

    vm.sshable.cmd("sudo install -d -m 0755 /etc/pg-metering")
    vm.sshable.write_file(NETWORK_METERING_CONFIG_PATH, JSON.generate(network_metering_config(provider)))
    vm.sshable.cmd("sudo /home/ubi/postgres/bin/apply-metering-config")
  end

  def network_metering_config(provider)
    loc = resource.location
    partitions = loc.provider_ip_ranges_dataset
      .select_hash_groups(:bucket_id, [Sequel.function(:concat, Sequel.cast("v", :text), :ip_version).as(:v), Sequel.cast(:cidrs, "text[]").as(:cidrs)])
      .transform_values!(&:to_h)

    {
      "version" => 1,
      "region" => loc.metering_region,
      "provider" => provider,
      "rules" => network_metering_rules(provider, partitions).sort_by { |r| r["priority"] },
    }
  end

  # Fork prepends to layer operator-specific buckets on top of the defaults.
  def network_metering_rules(provider, partitions)
    [
      {"id" => "internal", "priority" => 10, "label" => "internal", "cidrs" => INTERNAL_CIDRS},
      {"id" => "control_plane", "priority" => 20, "label" => "control_plane", "cidrs" => network_metering_control_plane_cidrs},
      {"id" => "excluded_svc", "priority" => 40, "label" => "excluded", "cidrs" => partitions.fetch("excluded_svc", EMPTY_CIDRS)},
      {"id" => "intra_region", "priority" => 50, "label" => "intra_region", "cidrs" => partitions.fetch("intra_region", EMPTY_CIDRS)},
      {"id" => "inter_region_t1", "priority" => 61, "label" => "inter_region_t1", "cidrs" => partitions.fetch("inter_region_t1", EMPTY_CIDRS)},
      {"id" => "public_internet", "priority" => 999, "label" => "public_internet", "type" => "catchall"},
    ]
  end

  # 0.0.0.0/0 and ::/0 are the Config defaults; drop those supernets or every
  # packet would be metered as control_plane.
  def network_metering_control_plane_cidrs
    cidrs = Config.control_plane_outbound_cidrs.reject { |c| c == "0.0.0.0/0" || c == "::/0" }
    v4, v6 = cidrs.partition { NetAddr.parse_net(it).is_a?(NetAddr::IPv4Net) }
    {"v4" => v4, "v6" => v6}
  end
end

# frozen_string_literal: true

require_relative "lib/casting_config_helpers"

begin
  require_relative ".env"
rescue LoadError
  # .env.rb is optional
  nil
end

# simplecov:disable
$stdout.sync = $stderr.sync = true if ENV["SYNC"] == "1"
# simplecov:enable

# Adapted from
# https://github.com/interagent/pliny/blob/fcc8f3b103ec5296bd754898fdefeb2fda2ab292/lib/template/config/config.rb.
#
# It is MIT licensed.

# Access all config keys like the following:
#
#     Config.database_url
#
# Each accessor corresponds directly to an ENV key, which has the same name
# except upcased, i.e. `DATABASE_URL`.
module Config
  extend CastingConfigHelpers

  def self.production?
    rack_env == "production"
  end

  def self.development?
    rack_env == "development"
  end

  def self.test?
    rack_env == "test"
  end

  def self.frozen_test?
    test? && clover_freeze?
  end

  def self.unfrozen_test?
    test? && !clover_freeze?
  end

  mandatory :clover_database_url, string, clear: true
  override :clover_database_url_web, clover_database_url, string, clear: true
  override :clover_database_url_respirate, clover_database_url, string, clear: true
  override :clover_database_url_monitor, clover_database_url, string, clear: true
  override :repartitioner_database_port, 5432, int
  mandatory :clover_column_encryption_key, base64, clear: true
  mandatory :clover_session_secret, base64, clear: true
  mandatory :rack_env, string

  override :clover_allow_account_creation, true, bool
  override :clover_admin_development_no_webauthn, false, bool
  override :clover_admin_links_to_clover, false, bool
  optional :clover_admin_oidc_provider_id, uuid
  override :clover_admin_oidc_groups, "", array(string)
  override :clover_admin_oidc_viewer_groups, "", array(string)
  optional :clover_runtime_token_secret, base64, clear: true
  optional :kms_decrypt_clover_column_encryption_key_with_arn, string
  optional :kms_decrypt_clover_column_encryption_key_with_gcp_kms_key, string
  optional :heartbeat_url, string
  optional :clover_database_root_certs, string
  override :clover_database_gcp_iam_auth_enabled, false, bool
  optional :clover_database_gcp_clover_login_sa, string
  optional :clover_database_gcp_clover_password_login_sa, string
  override :max_health_monitor_threads, 32, int
  override :max_metrics_export_threads, 32, int
  optional :omniauth_github_id, string, clear: true
  optional :omniauth_github_secret, string, clear: true
  optional :omniauth_google_id, string, clear: true
  optional :omniauth_google_secret, string, clear: true
  optional :hetzner_ssh_private_key, string, clear: true
  optional :hetzner_ssh_private_key_passphrase, string, clear: true
  optional :operator_ssh_public_keys, string
  override :staging, false, bool
  override :clover_freeze, false, bool
  optional :override_dir, string

  # simplecov:disable
  override :mail_driver, (production? ? :smtp : :logger), symbol
  override :mail_from, (production? ? nil : "dev@example.com"), string
  # simplecov:enable
  # Some email services use a secret token for both user and password,
  # so clear them both.
  optional :smtp_user, string, clear: true
  optional :smtp_password, string, clear: true
  optional :smtp_hostname, string
  override :smtp_port, 587, int
  override :smtp_tls, true, bool

  override :base_url, "http://localhost:9292", string
  override :admin_url, "http://admin.localhost:9292", string
  override :database_timeout, 10, int
  override :database_timeout_web, Config.database_timeout, int
  override :database_timeout_respirate, Config.database_timeout, int
  override :database_timeout_monitor, Config.database_timeout, int
  override :db_pool, 5, int
  override :db_pool_web, Config.db_pool, int
  override :db_pool_respirate, Config.db_pool, int
  override :db_pool_monitor, Config.db_pool, int
  override :validate_migration_dates, true, bool
  override :dispatcher_max_threads, 8, int
  override :dispatcher_min_threads, 1, int
  override :dispatcher_queue_size_ratio, 4, float
  override :recursive_tag_limit, 32, int
  override :root, File.expand_path(__dir__), string
  override :aws_role_session_name, "ubi", string
  # simplecov:disable
  override :provider_resource_tag_value, (development? ? ENV.fetch("USER", "true") : "true"), string
  # simplecov:enable
  override :clover_database_rds_iam_auth_enabled, false, bool
  optional :hetzner_user, string, clear: true
  optional :hetzner_password, string, clear: true
  override :hetzner_connection_string, "https://robot-ws.your-server.de", string
  optional :leaseweb_api_key, string, clear: true
  optional :leaseweb_eu_api_key, string, clear: true
  override :leaseweb_connection_string, "https://api.leaseweb.com", string
  override :managed_service, false, bool
  override :sanctioned_countries, "CU,IR,KP,SY", array(string)
  override :hetzner_ssh_public_key, nil, string
  override :minimum_invoice_charge_threshold, 0.5, float
  optional :cloudflare_turnstile_site_key, string
  optional :cloudflare_turnstile_secret_key, string
  optional :e2e_cloudflare_api_token, string, clear: true
  optional :e2e_cloudflare_parent_zone_name, string
  override :allow_unspread_servers, !production?, bool
  override :control_plane_outbound_cidrs, "0.0.0.0/0,::/0", array(string)
  override :pg_network_metering_enabled, false, bool
  override :private_link_service_enabled, false, bool
  override :vpc_peering_enabled, false, bool
  optional :git_commit_hash, string
  optional :ip_from_header, string
  optional :ubid_routing_stamp, match?(/\A[0-9a-hj-km-np-tv-z]{2}\z/)
  optional :ipv4_subnet_collision_check_disabled, bool

  # GitHub Runner App
  optional :github_app_name, string
  optional :github_app_id, string
  optional :github_app_client_id, string, clear: true
  optional :github_app_client_secret, string, clear: true
  optional :github_app_private_key, string, clear: true
  optional :github_app_webhook_secret, string, clear: true
  optional :vm_pool_project_id, uuid
  optional :github_runner_service_project_id, uuid
  optional :github_runner_metrics_project_id, uuid
  override :enable_github_workflow_poller, true, bool
  optional :github_runner_aws_location_id, uuid
  optional :github_runner_gcp_location_id, uuid
  optional :github_runner_gcp_private_subnet_id, uuid
  override :github_runner_aws_spot_instance_enabled, false, bool
  optional :github_runner_aws_spot_instance_max_price_per_vcpu, float
  override :github_runner_aws_spill_threshold_seconds, 30, int
  override :github_runner_aws_spill_vcpu_capacity, 100, int
  override :github_runner_aws_spill_installation_capacity, 50, int
  override :aws_terminate_instances_interval_seconds, 10, int
  override :aws_terminate_instances_batch_size, 200, int
  # 0 disables the limit on unallocated runner VMs
  override :github_runner_allocation_slots, 1000, int

  # GitHub Cache
  optional :github_cache_blob_storage_endpoint, string
  optional :github_cache_blob_storage_region, string
  optional :github_cache_blob_storage_access_key, string, clear: true
  optional :github_cache_blob_storage_secret_key, string, clear: true
  optional :github_cache_blob_storage_account_id, string
  optional :github_cache_blob_storage_api_key, string, clear: true
  override :github_cache_blob_storage_use_account_token, false, bool

  # Minio
  override :minio_host_name, "minio.ubicloud.com", string
  optional :minio_service_project_id, uuid
  override :minio_version, "minio_20250723155402.0.0_amd64", string

  # Parseable
  optional :parseable_service_project_id, uuid
  override :parseable_host_name, "logs.ubicloud.com", string
  override :parseable_version, "v2.6.5", string
  optional :parseable_endpoint_override, string

  # VictoriaMetrics
  optional :victoria_metrics_service_project_id, uuid
  override :victoria_metrics_host_name, "metrics.ubicloud.com", string
  override :victoria_metrics_version, "v1.157.0", string
  optional :victoria_metrics_endpoint_override, string
  optional :api_metrics_service_project_id, uuid
  optional :control_plane_metrics_service_project_id, uuid
  override :api_metrics_report_enabled, false, bool
  override :control_plane_metrics_report_enabled, false, bool
  override :api_metrics_store_dir, File.join(Dir.pwd, "var", "api_metrics"), string

  # Puma
  override :puma_worker_refresh_deadline, 80, float

  # Vhost Block Backend
  override :vhost_block_backend_version, "v0.7.0", string

  # Rotate a storage volume's key-encryption key once it reaches this age.
  override :storage_kek_rotation_interval_days, 700, int

  # Boot Images
  override :default_boot_image_name, "ubuntu-noble", string

  # Machine Images
  override :machine_image_max_size_gib, 40, int
  optional :machine_images_service_project_id, uuid

  # Pagerduty
  optional :pagerduty_key, string, clear: true
  optional :pagerduty_log_link, string

  # incident.io
  optional :incidentio_key, string, clear: true
  optional :incidentio_alert_source_config_id, string

  # Postgres
  optional :postgres_service_project_id, uuid
  override :postgres_boot_disk_size_gib, 16, int
  override :postgres_service_hostname, "postgres.ubicloud.com", string
  override :postgres_service_hostname_v3, "pg.ubicloud.app", string
  override :postgres_hostname_version_default, "v3", string
  override :postgres_default_image_family, "ubuntu-2604", string
  optional :postgres_notification_email, string
  override :postgres_unplanned_failover_notification_enabled, false, bool
  override :aws_postgres_iam_access, false, bool
  override :aws_postgres_blob_storage_iam_sweep, true, bool
  override :gcp_postgres_iam_access, false, bool
  override :gcp_postgres_dual_nic, false, bool
  override :gcp_postgres_mgmt_net4, "100.64.32.0/19", string
  override :gcp_postgres_mgmt_iap, false, bool
  override :postgres_internal_firewall_cidrs, "", array(string)

  # Logging
  optional :database_logger_level, string
  optional :ingest_key, string, clear: true
  optional :otel_exporter_otlp_endpoint, string

  # Pry audit archive (S3 Object Lock, Compliance mode)
  optional :pry_audit_bucket, string
  optional :pry_audit_region, string
  optional :pry_audit_endpoint, string
  optional :pry_audit_access_key, string, clear: true
  optional :pry_audit_secret_key, string, clear: true
  override :pry_audit_retention_years, 6, int

  # Ubicloud Images (Minio)
  override :ubicloud_images_bucket_name, "ubicloud-images", string
  optional :ubicloud_images_blob_storage_endpoint, string
  optional :ubicloud_images_blob_storage_access_key, string, clear: true
  optional :ubicloud_images_blob_storage_secret_key, string, clear: true
  optional :ubicloud_images_blob_storage_certs, string

  # Deleted record archival
  optional :deleted_record_archive_endpoint, string
  optional :deleted_record_archive_bucket, string
  optional :deleted_record_archive_access_key, string, clear: true
  optional :deleted_record_archive_secret_key, string, clear: true
  override :deleted_record_archive_window_seconds, 60 * 10, int

  # Ubicloud Images (R2)
  optional :ubicloud_images_r2_bucket_name, string
  optional :ubicloud_images_r2_endpoint, string
  optional :ubicloud_images_r2_access_key, string, clear: true
  optional :ubicloud_images_r2_secret_key, string, clear: true

  override :github_ubuntu_2204_x64_aws_ami_version, "ami-07c382512acb28097", string
  override :github_ubuntu_2404_x64_aws_ami_version, "ami-04a39b939966cddfe", string
  override :github_ubuntu_2604_x64_aws_ami_version, "ami-018f829e11b9e9952", string
  override :github_ubuntu_2204_arm64_aws_ami_version, "ami-0d5dafd38d506fa00", string
  override :github_ubuntu_2404_arm64_aws_ami_version, "ami-022049c9683cb3351", string
  override :github_ubuntu_2604_arm64_aws_ami_version, "ami-07050887582e851f6", string
  override :github_ubuntu_2204_x64_gce_image, "projects/ubicloud-images/global/images/github-ubuntu-2204-20261124-0-1", string
  override :github_ubuntu_2404_x64_gce_image, "projects/ubicloud-images/global/images/github-ubuntu-2404-20261124-0-1", string
  override :github_ubuntu_2604_x64_gce_image, "projects/ubicloud-images/global/images/github-ubuntu-2604-20261124-0-1", string
  override :postgres_gce_image_gcp_project_id, "ubicloud-images", string

  # Allocator
  override :allocator_target_host_utilization, 0.72, float
  override :allocator_target_premium_host_utilization, 0.85, float
  override :allocator_max_random_score, 0.1, float
  override :allocator_max_host_attempts, 5, int
  override :allocator_large_storage_device_gib, 4096, int
  override :allocator_protected_large_storage_location_ids, "caa7a807-36c5-8420-a75c-f906839dad71", array(uuid)
  # Percentage of GitHub Action VMs to run with CloudHypervisor 53.0, while it is being gradually rolled out
  override :github_actions_ch_53_percent, 0.0, float

  # e2e
  override :e2e_hetzner_server_id, nil, string
  optional :e2e_github_installation_id, string
  override :is_e2e, false, bool
  optional :e2e_aws_access_key, string, clear: true
  optional :e2e_aws_secret_key, string, clear: true
  optional :e2e_aws_assume_role, string
  optional :e2e_gcp_credentials_base64_json, string, clear: true
  optional :e2e_cache_proxy_download_url, string
  optional :e2e_cache_proxy_arm64_download_url, string
  optional :e2e_machine_images_endpoint, string
  optional :e2e_machine_images_bucket, string
  optional :e2e_machine_images_access_key, string, clear: true
  optional :e2e_machine_images_secret_key, string, clear: true
  optional :e2e_custom_kernel_version, string

  # Local e2e
  optional :local_e2e_postgres_test_project_id, uuid

  # Rollouts
  optional :rollouts_project_id, uuid
  # Locations that boot image and rhizome rollouts update. Boot image rollouts
  # update them in this order. Defaults to github-runners, hetzner-fsn1,
  # hetzner-hel1 and leaseweb-wdc02.
  override :rollout_stage_location_ids, "6b9ef786-b842-8420-8c65-c25e3d4bdf3d,caa7a807-36c5-8420-a75c-f906839dad71,1f214853-0bc4-8020-b910-dffb867ef44f,e0865080-9a3d-8020-a812-f5817c7afe7f", array(uuid)
  # Locations where a rhizome rollout first updates a single host and tests it
  # with a new VM. Defaults to hetzner-fsn1 and leaseweb-wdc02.
  override :rollout_rhizome_initial_location_ids, "caa7a807-36c5-8420-a75c-f906839dad71,e0865080-9a3d-8020-a812-f5817c7afe7f", array(uuid)

  # Load Balancer
  optional :load_balancer_service_project_id, uuid
  optional :load_balancer_service_hostname, string
  override :load_balancer_service_hostname_v2, Config.load_balancer_service_hostname, string
  override :load_balancer_hostname_version_default, 2, int

  # ACME
  # The following are optional because they are only needed in production.
  # They are not needed in development or test.
  optional :acme_email, string
  override :acme_directory, "https://acme.zerossl.com/v2/DV90", string
  optional :acme_eab_kid, string, clear: true
  optional :acme_eab_hmac_key, string, clear: true

  # AI
  optional :inference_endpoint_service_project_id, uuid
  optional :huggingface_token, string, clear: true
  override :inference_dns_zone, "ai.ubicloud.com", string
  optional :inference_router_access_token, string, clear: true
  override :inference_router_release_tag, "v0.1.8", string

  # DNS
  optional :dns_service_project_id, uuid

  # Kubernetes
  optional :kubernetes_service_project_id, uuid
  optional :kubernetes_service_hostname, string
  override :kubernetes_service_hostname_v2, Config.kubernetes_service_hostname, string
  override :kubernetes_hostname_version_default, 2, int

  # Billing
  optional :stripe_secret_key, string, clear: true
  override :annual_non_dutch_eu_sales_exceed_threshold, false, bool
  optional :invalid_vat_notification_email, string
  override :invoices_bucket_name, "ubicloud-invoices", string
  optional :invoices_blob_storage_endpoint, string
  optional :invoices_blob_storage_access_key, string, clear: true
  optional :invoices_blob_storage_secret_key, string, clear: true

  # Monitoring
  optional :monitoring_service_project_id, uuid
  override :host_packet_loss_page_percent, 0.1, float
  override :host_packet_loss_resolve_percent, 0.05, float
  override :host_packet_loss_window_minutes, 60, int
  override :host_packet_loss_min_pair_sent_per_hour, 5000, int
  override :host_packet_loss_reconcile_batch_size, 100, int
end

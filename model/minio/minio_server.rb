# frozen_string_literal: true

require_relative "../../model"

class MinioServer < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :vm
  many_to_one :pool, key: :minio_pool_id, class: :MinioPool
  one_through_one :cluster, join_table: :minio_pool, left_primary_key: :minio_pool_id, left_key: :id, class: :MinioCluster, read_only: true

  plugin ResourceMethods, redacted_columns: :cert, encrypted_columns: :cert_key
  plugin SemaphoreMethods, :checkup, :destroy, :restart, :reconfigure, :refresh_certificates, :initial_provisioning, :switch_to_public_certs, :pin_net_threads, :cert_renewed, :configure_metrics
  include HealthMonitorMethods
  include MetricsTargetMethods

  # Cluster-wide collectors report the same deployment state from every
  # server, so only the server with the lowest index scrapes them. Per-bucket
  # usage is left out, as its cardinality grows with the bucket count.
  NODE_METRICS_PATHS = %w[/api/requests /system /debug/go /scanner].freeze
  CLUSTER_METRICS_PATHS = %w[/cluster/health /cluster/usage/objects /cluster/erasure-set].freeze

  def generate_etc_hosts_entry
    entries = ["127.0.0.1 #{hostname}"]
    entries += cluster.servers.reject { it.id == id }.map do |server|
      "#{server.public_ipv4_address} #{server.hostname}"
    end
    entries.join("\n")
  end

  def hostname
    "#{cluster.name}#{index}.#{Config.minio_host_name}"
  end

  def private_ipv4_address
    vm.private_ipv4.to_s
  end

  def public_ipv4_address
    vm.ip4_string
  end

  def minio_volumes
    cluster.pools.map do |pool|
      pool.volumes_url
    end.join(" ")
  end

  def ip4_url
    "https://#{public_ipv4_address}:9000"
  end

  def endpoint
    cluster.dns_zone ? "#{hostname}:9000" : "#{public_ipv4_address}:9000"
  end

  def init_health_monitor_session
    socket_path = File.join(Dir.pwd, "var", "health_monitor_sockets", "ms_#{public_ipv4_address}")
    FileUtils.rm_rf(socket_path)
    FileUtils.mkdir_p(socket_path)

    ssh_session = vm.sshable.start_fresh_session
    ssh_session.forward.local(UNIXServer.new(File.join(socket_path, "health_monitor_socket")), private_ipv4_address, 9000)
    {
      ssh_session:,
      minio_client: client(socket: File.join("unix://", socket_path, "health_monitor_socket")),
    }
  end

  def init_metrics_export_session
    {ssh_session: vm.sshable.start_fresh_session}
  end

  def metrics_config
    bearer_token = JWT.encode({sub: cluster.admin_user, iss: "prometheus"}, cluster.admin_password, "HS512")
    paths = (cluster.servers.first.id == id) ? NODE_METRICS_PATHS + CLUSTER_METRICS_PATHS : NODE_METRICS_PATHS

    {
      endpoints: paths.map { {url: "https://localhost:9000/minio/metrics/v3#{it}", bearer_token:} },
      max_file_retention: 120,
      interval: "15s",
      additional_labels: {ubicloud_resource_id: cluster.ubid, instance: ubid},
      metrics_dir: "/home/ubi/minio/metrics",
      project_id: Config.monitoring_service_project_id,
    }
  end

  def server_data(client = self.client)
    server_data = JSON.parse(client.admin_info.body)["servers"]
    if cluster.server_count == 1
      server_data.first
    else
      server_data.find { it["endpoint"] == endpoint }
    end
  end

  def check_pulse(session:, previous_pulse:)
    reading = begin
      server_data = self.server_data(session[:minio_client])
      (server_data["state"] == "online" && server_data["drives"].all? { it["state"] == "ok" }) ? "up" : "down"
    rescue
      "down"
    end
    pulse = aggregate_readings(previous_pulse:, reading:)

    if pulse[:reading] == "down" && pulse[:reading_rpt] > 5 && Time.now - pulse[:reading_chg] > 30 && !checkup_set?(cached: false)
      incr_checkup
    end

    pulse
  end

  def needs_event_loop_for_pulse_check?
    true
  end

  def server_url
    cluster.url || ip4_url
  end

  def client(socket: nil)
    Minio::Client.new(
      endpoint: server_url,
      access_key: cluster.admin_user,
      secret_key: cluster.admin_password,
      ssl_ca_data: cluster.root_certs,
      socket:,
    )
  end
end

# Table: minio_server
# Columns:
#  id                          | uuid                     | PRIMARY KEY
#  index                       | integer                  | NOT NULL
#  minio_pool_id               | uuid                     |
#  vm_id                       | uuid                     | NOT NULL
#  cert                        | text                     |
#  cert_key                    | text                     |
#  certificate_last_checked_at | timestamp with time zone | NOT NULL DEFAULT now()
# Indexes:
#  minio_server_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  minio_server_minio_pool_id_fkey | (minio_pool_id) REFERENCES minio_pool(id)
#  minio_server_vm_id_fkey         | (vm_id) REFERENCES vm(id)

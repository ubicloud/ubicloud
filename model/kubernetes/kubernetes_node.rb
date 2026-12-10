#  frozen_string_literal: true

require_relative "../../model"

class KubernetesNode < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :vm, read_only: true
  many_to_one :kubernetes_cluster, read_only: true
  many_to_one :kubernetes_nodepool, read_only: true

  plugin ResourceMethods
  plugin SemaphoreMethods, :destroy, :retire, :checkup, :renew_certs, :configure_metrics
  include HealthMonitorMethods
  include MetricsTargetMethods

  MESH_STATUS_FILE_PATH = "/var/lib/ubicsi/mesh_status.json"
  MAX_MESH_STATUS_SIZE = 1024 * 1024

  def sshable
    vm.sshable
  end

  def control_plane?
    kubernetes_nodepool_id.nil?
  end

  def init_health_monitor_session
    {
      ssh_session: sshable.start_fresh_session,
    }
  end

  def init_metrics_export_session
    {
      ssh_session: sshable.start_fresh_session,
    }
  end

  FEDERATE_MATCHES = [
    "{__name__=~\"ubicloud:.*\"}",
    "apiserver_current_inflight_requests",
    "apiserver_storage_size_bytes",
    "scheduler_pending_pods",
  ].freeze

  def metrics_config
    endpoints = ["http://localhost:9100/metrics"]
    if control_plane?
      query = URI.encode_www_form(FEDERATE_MATCHES.map { ["match[]", it] })
      endpoints << "http://localhost:9090/federate?#{query}"
    end

    {
      endpoints:,
      max_file_retention: 120,
      interval: "15s",
      additional_labels: {
        ubicloud_resource_id: kubernetes_cluster.ubid,
        ubicloud_resource_role: control_plane? ? "control-plane" : "worker",
        instance: name,
        nodepool: kubernetes_nodepool&.name,
      }.compact,
      exclude_metrics: ["^(# (HELP|TYPE) )?node_scrape_collector_"],
      metrics_dir: "/home/ubi/kubernetes/metrics",
      project_id: Config.kubernetes_service_project_id,
    }
  end

  def metrics_backlog_page_tag
    "KubernetesMetricsBacklogHigh"
  end

  def export_metrics(session:, tsdb_client:)
    session[:export_count] ||= 0
    session[:export_count] += 1

    observe_metrics_backlog(session) if session[:export_count] % 12 == 1

    super
  end

  MAX_SCRAPE_FILE_SIZE = 2 * 1024 * 1024

  def read_scrape_file(session, file)
    sshable.cmd("cat :metrics_dir/done/:file", metrics_dir:, file:, session: session[:ssh_session], timeout: 10, max_output: MAX_SCRAPE_FILE_SIZE, log: false)
  end

  def check_pulse(session:, previous_pulse:)
    reading = begin
      available_result = check_mesh_availability(session[:ssh_session])
      if available_result[:available]
        "up"
      else
        Clog.emit("Mesh connectivity issue detected", {kubernetes_node_mesh: {ubid:, **available_result}})
        "down"
      end
    rescue IOError, Errno::ECONNRESET
      raise
    rescue => e
      Clog.emit("Exception in KubernetesNode pulse check", Util.exception_to_hash(e, into: {ubid:}))
      "down"
    end
    pulse = aggregate_readings(previous_pulse:, reading:)

    if pulse[:reading] == "down" && pulse[:reading_rpt] > 5 && Time.now - pulse[:reading_chg] > 30 && !checkup_set?(cached: false)
      incr_checkup
    end

    pulse
  end

  def available?
    check_mesh_availability[:available]
  rescue => e
    Clog.emit("Failed to check mesh availability", Util.exception_to_hash(e, into: {ubid:}))
    false
  end

  # ssh_session is optional to allow nexus to call available? without an active session
  def check_mesh_availability(ssh_session = nil)
    command = "echo $(date +%s) $(stat -c %Y :MESH_STATUS_FILE_PATH 2>/dev/null || echo 0); cat :MESH_STATUS_FILE_PATH 2>/dev/null || echo -n"
    output = if ssh_session
      sshable.cmd(command, MESH_STATUS_FILE_PATH:, session: ssh_session, max_output: MAX_MESH_STATUS_SIZE, log: false)
    else
      sshable.cmd(command, MESH_STATUS_FILE_PATH:, max_output: MAX_MESH_STATUS_SIZE)
    end
    timestamps, file_content = output.split("\n", 2)
    now, modified_at = timestamps.split.map! { Integer(it, 10) }

    if file_content.empty?
      return {available: true} # File doesn't exist yet - CSI not updated, consider healthy
    end

    stale_for = now - modified_at
    if stale_for > 15 * 60
      return {available: false, stale_for:}
    end

    status = JSON.parse(file_content)
    pods_status = status["pods"]
    external_status = status["external_endpoints"]
    mtr_results = status["mtr_results"]&.map { |name, v| v.merge("name" => name) }
    api_error = status["api_error"]

    if api_error
      return {available: false, api_error:, mtr_results:}
    end

    unreachable_pods = pods_status.select { |_, v| v["reachable"] == false }
    unreachable_external = external_status.select { |_, v| v["reachable"] == false }

    if unreachable_pods.any? || unreachable_external.any?
      {
        available: false,
        unreachable_pods: unreachable_pods.keys,
        unreachable_external: unreachable_external.keys,
        pod_errors: unreachable_pods.map { |name, v| v.merge("name" => name) },
        external_errors: unreachable_external.map { |name, v| v.merge("name" => name) },
        mtr_results:,
      }
    else
      {available: true}
    end
  end

  def billing_records
    if kubernetes_nodepool
      [
        {type: "KubernetesWorkerVCpu", family: vm.family, amount: BigDecimal(vm.vcpus)},
        {type: "KubernetesWorkerStorage", family: "standard", amount: BigDecimal(vm.storage_size_gib)},
      ]
    else
      [
        {type: "KubernetesControlPlaneVCpu", family: vm.family, amount: BigDecimal(vm.vcpus)},
      ]
    end
  end

  def install_rhizome
    Strand.create(prog: "InstallRhizome", label: "start", stack: [{subject_id: vm.sshable.id, target_folder: "kubernetes"}])
  end

  def cert_expire_at
    enddate = sshable.cmd("sudo openssl x509 -enddate -noout -in /etc/kubernetes/pki/apiserver.crt").chomp.delete_prefix("notAfter=")
    Time.strptime(enddate.sub(/\bGMT\z/, "+0000"), "%b %e %H:%M:%S %Y %z")
  end

  def name
    vm.name
  end

  def pending_pvs
    pvs = JSON.parse(kubernetes_cluster.client.kubectl("get pv -ojson"))["items"]
    pvs.select do |pv|
      pv.dig("metadata", "annotations", "csi.ubicloud.com/old-pvc-object") &&
        pv.dig("spec", "persistentVolumeReclaimPolicy") == "Retain" &&
        pv.dig("spec", "nodeAffinity", "required", "nodeSelectorTerms", 0,
          "matchExpressions", 0, "values", 0) == name
    end
  end
end

# Table: kubernetes_node
# Columns:
#  id                     | uuid                     | PRIMARY KEY
#  created_at             | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  vm_id                  | uuid                     | NOT NULL
#  kubernetes_cluster_id  | uuid                     | NOT NULL
#  kubernetes_nodepool_id | uuid                     |
#  state                  | text                     | NOT NULL DEFAULT 'active'::text
# Indexes:
#  kubernetes_node_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  kubernetes_node_kubernetes_cluster_id_fkey  | (kubernetes_cluster_id) REFERENCES kubernetes_cluster(id)
#  kubernetes_node_kubernetes_nodepool_id_fkey | (kubernetes_nodepool_id) REFERENCES kubernetes_nodepool(id)
#  kubernetes_node_vm_id_fkey                  | (vm_id) REFERENCES vm(id)

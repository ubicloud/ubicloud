# frozen_string_literal: true

require "forwardable"

require_relative "../../lib/util"

class Prog::Parseable::ParseableServerNexus < Prog::Base
  subject_is :parseable_server

  extend Forwardable

  def_delegators :parseable_server, :vm, :resource

  def self.assemble(parseable_resource)
    DB.transaction do
      ubid = ParseableServer.generate_ubid
      vm_st = Prog::Vm::Nexus.assemble_with_sshable(
        Config.parseable_service_project_id,
        sshable_unix_user: "ubi",
        location_id: parseable_resource.location.id,
        name: ubid.to_s,
        size: parseable_resource.target_vm_size,
        storage_volumes: [
          {encrypted: true, size_gib: 30},
          {encrypted: true, size_gib: parseable_resource.target_storage_size_gib},
        ],
        boot_image: "ubuntu-noble",
        private_subnet_id: parseable_resource.private_subnet_id,
        enable_ip4: true,
      )

      id = ubid.to_uuid
      parseable_server = ParseableServer.create_with_id(id, parseable_resource_id: parseable_resource.id, vm_id: vm_st.id)
      strand = Strand.create_with_id(parseable_server, prog: "Parseable::ParseableServerNexus", label: "start")
      parseable_server.incr_initial_provisioning
      strand
    end
  end

  label def start
    nap 5 unless vm.strand.label == "wait"

    register_deadline("wait", 10 * 60, message: "finish setup")

    cert, cert_key = create_certificate
    parseable_server.update(cert:, cert_key:)

    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    bud Prog::BootstrapRhizome, {"target_folder" => "parseable", "subject_id" => vm.id, "user" => "ubi"}

    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(:create_parseable_user)
  end

  label def create_parseable_user
    begin
      vm.sshable.cmd("sudo groupadd -f --system parseable")
      vm.sshable.cmd("sudo useradd --no-create-home --system -g parseable parseable")
    rescue => ex
      raise unless ex.message.include?("already exists")
    end

    hop_install
  end

  label def install
    case vm.sshable.d_check("install_parseable")
    when "Succeeded"
      vm.sshable.d_clean("install_parseable")
      hop_mount_data_disk
    when "Failed", "NotStarted"
      vm.sshable.d_run("install_parseable", "/home/ubi/parseable/bin/install", Config.parseable_version)
    end
    nap 5
  end

  label def mount_data_disk
    case vm.sshable.d_check("format_parseable_disk")
    when "Succeeded"
      vm.sshable.cmd("sudo mkdir -p /dat/parseable")
      volume = vm.vm_storage_volumes_dataset.order_by(:disk_index).where(Sequel[:vm_storage_volume][:boot] => false).first
      device_path = volume.device_path
      vm.sshable.cmd("sudo common/bin/add_to_fstab :device_path /dat/parseable ext4 defaults 0 0", device_path:)
      vm.sshable.cmd("mountpoint -q /dat/parseable || sudo mount :device_path /dat/parseable", device_path:)
      vm.sshable.cmd("sudo chown -R parseable:parseable /dat/parseable")

      hop_configure
    when "Failed", "NotStarted"
      volume = vm.vm_storage_volumes_dataset.order_by(:disk_index).where(Sequel[:vm_storage_volume][:boot] => false).first
      device_path = volume.device_path
      vm.sshable.d_run("format_parseable_disk", "mkfs.ext4", device_path)
    end
    nap 5
  end

  label def configure
    case vm.sshable.d_check("configure_parseable")
    when "Succeeded"
      vm.sshable.d_clean("configure_parseable")
      hop_configure_metrics
    when "Failed", "NotStarted"
      config_json = JSON.generate({
        admin_user: resource.admin_user,
        admin_password: resource.admin_password,
        cert: parseable_server.cert,
        cert_key: parseable_server.cert_key,
        ca_bundle: resource.root_certs,
        blob_storage_url: resource.blob_storage_endpoint,
        blob_storage_bucket: resource.bucket_name,
        blob_storage_access_key: resource.blob_storage_access_key,
        blob_storage_secret_key: resource.blob_storage_secret_key,
        blob_storage_ca_bundle: resource.blob_storage.root_certs,
        memory_gib: vm.memory_gib,
      })

      vm.sshable.d_run("configure_parseable", "/home/ubi/parseable/bin/configure", stdin: config_json)
    end
    nap 5
  end

  label def configure_metrics
    metrics_config = parseable_server.metrics_config
    metrics_dir = metrics_config[:metrics_dir]
    config_path = "#{metrics_dir}/config.json"
    vm.sshable.cmd("mkdir -p :metrics_dir", metrics_dir:)
    vm.sshable.write_file(config_path, metrics_config.to_json, user: :current)
    # config.json embeds the parseable admin credentials, so keep it readable
    # only by the ubi user that runs the collector.
    vm.sshable.cmd("chmod 600 :config_path", config_path:)

    metrics_service = <<SERVICE
[Unit]
Description=Parseable Metrics Collection

[Service]
Type=oneshot
User=ubi
ExecStart=/home/ubi/common/bin/metrics-collector #{metrics_dir}
StandardOutput=journal
StandardError=journal
SERVICE
    vm.sshable.write_file("/etc/systemd/system/parseable-metrics.service", metrics_service)

    metrics_interval = metrics_config[:interval] || "15s"
    metrics_timer = <<TIMER
[Unit]
Description=Run Parseable Metrics Collection Periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=#{metrics_interval}
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER
    vm.sshable.write_file("/etc/systemd/system/parseable-metrics.timer", metrics_timer)

    vm.sshable.cmd("sudo systemctl daemon-reload")
    vm.sshable.cmd("sudo systemctl enable --now parseable-metrics.timer")

    when_initial_provisioning_set? do
      hop_add_dns_records
    end

    hop_wait
  end

  label def add_dns_records
    nap 5 unless parseable_server.healthy?

    resource.dns_zone&.insert_record(record_name: resource.hostname, type: "A", ttl: 10, data: vm.ip4_string)
    resource.dns_zone&.insert_record(record_name: resource.hostname, type: "AAAA", ttl: 10, data: vm.ip6_string)
    decr_initial_provisioning

    hop_wait
  end

  label def wait
    when_checkup_set? do
      hop_unavailable if !available?
      decr_checkup
    end

    when_reconfigure_set? do
      decr_reconfigure
      hop_configure
    end

    when_configure_metrics_set? do
      decr_configure_metrics
      hop_configure_metrics
    end

    when_restart_set? do
      decr_restart
      clear_restart_state
      daemonized_restart
    end

    if parseable_server.certificate_last_checked_at < Time.now - 60 * 60 * 24 * 30 # ~1 month
      hop_refresh_certificates
    end

    nap 60 * 60 * 24 * 30
  end

  label def refresh_certificates
    cert, cert_key = create_certificate
    parseable_server.update(cert:, cert_key:, certificate_last_checked_at: Time.now)

    incr_reconfigure
    hop_wait
  end

  label def unavailable
    register_deadline("wait", 10 * 60, message: "become available")

    if available?
      decr_checkup
      clear_restart_state
      hop_wait
    end

    # An operator can incr_restart to force another restart when the first
    # one didn't bring the server back.
    when_restart_set? do
      decr_restart
      clear_restart_state
    end

    daemonized_restart
    nap 5
  end

  label def destroy
    register_deadline(nil, 10 * 60, message: "finish destroying")
    decr_destroy

    # delete_record with nil data deletes the records of every server.
    [["A", vm.ip4_string], ["AAAA", vm.ip6_string]].each do |type, data|
      resource.dns_zone&.delete_record(record_name: resource.hostname, type:, data:) if data
    end

    Semaphore.incr(strand.children_dataset.select(:id), "destroy")
    hop_stop_parseable
  end

  # A graceful stop uploads the staged logs before the data disk goes away.
  label def stop_parseable
    case vm.sshable.d_check("stop_parseable")
    when "Succeeded"
      hop_wait_children_destroyed
    when "Failed"
      Clog.emit("Failed to stop parseable before destroy", {parseable_stop_failed: {ubid: parseable_server.ubid}})
      hop_wait_children_destroyed
    when "NotStarted"
      vm.sshable.d_run("stop_parseable", "sudo", "systemctl", "stop", "parseable")
    end

    nap 5
  rescue *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError => ex
    Clog.emit("Failed to stop parseable before destroy", Util.exception_to_hash(ex, into: {ubid: parseable_server.ubid}))
    hop_wait_children_destroyed
  end

  label def wait_children_destroyed
    reap(nap: 5) do
      vm.incr_destroy
      parseable_server.destroy

      pop "parseable server destroyed"
    end
  end

  def available?
    return true if parseable_server.initial_provisioning_set?

    parseable_server.client.healthy?
  rescue => ex
    Clog.emit("parseable server is down", {parseable_server_down: Util.exception_to_hash(ex, into: {ubid: parseable_server.ubid})})
    false
  end

  def daemonized_restart
    case vm.sshable.d_check("restart_parseable")
    when "Succeeded"
      # Restart already issued; parseable needs a few minutes to come up.
      # Keep the marker and wait instead of restarting every checkup cycle.
      return true
    when "Failed", "NotStarted"
      vm.sshable.d_run("restart_parseable", "systemctl", "restart", "parseable")
    end
    false
  end

  def clear_restart_state
    vm.sshable.d_clean("restart_parseable") if vm.sshable.d_check("restart_parseable") == "Succeeded"
  end

  def create_certificate
    root_cert = OpenSSL::X509::Certificate.new(resource.root_cert_1)
    root_cert_key = OpenSSL::PKey::EC.new(resource.root_cert_key_1)
    if root_cert.not_after < Time.now + 60 * 60 * 24 * 365 * 1
      root_cert = OpenSSL::X509::Certificate.new(resource.root_cert_2)
      root_cert_key = OpenSSL::PKey::EC.new(resource.root_cert_key_2)
    end

    ip_san = (Config.development? || Config.is_e2e) ? ",IP:#{vm.ip4},IP:#{vm.ip6}" : nil

    Util.create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{resource.ubid} Server Certificate",
      extensions: ["subjectAltName=DNS:#{resource.hostname},DNS:#{resource.hostname}#{ip_san}", "keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=serverAuth"],
      duration: 60 * 60 * 24 * 30 * 6, # ~6 months
      issuer_cert: root_cert,
      issuer_key: root_cert_key,
    ).map(&:to_pem)
  end
end

# frozen_string_literal: true

# A gateway that runs on an ember host itself. A connection to one of the
# host's own embers is served without leaving the machine: there is no proxy
# VM in the path and no IPsec hop, because the host already routes a slot's
# address into its namespace and the slot already accepts the host as a
# source. The on-host gateway dials the ember directly.
#
# This serves embers local to the host. A location with a single host (or, in
# time, locality routing that lands a connection on its ember's host) needs no
# cross-host path; that is deliberately out of scope here.
class Prog::Postgres::GatewayHostNexus < Prog::Base
  subject_is :postgres_gateway_host

  WORKDIR = "/postgres-gateway"

  def self.assemble(postgres_gateway_id, vm_host_id)
    DB.transaction do
      host = PostgresGatewayHost.create_with_id(vm_host_id, postgres_gateway_id:)
      Strand.create_with_id(host, prog: "Postgres::GatewayHostNexus", label: "start")
      host
    end
  end

  label def start
    register_deadline("wait", 15 * 60, message: "finish setup")
    hop_setup
  end

  # Idempotent and re-entered on reconfigure: everything is written rather than
  # appended, and restarting the gateway only drops connections, which clients
  # reopen.
  label def setup
    sshable.cmd("sudo mkdir -p :dir", dir: WORKDIR)
    sshable.cmd("id -u postgres-gateway >/dev/null 2>&1 || " \
                "sudo useradd --system --no-create-home --shell /usr/sbin/nologin postgres-gateway")
    install_binary
    write_certificates
    write_unit
    sshable.cmd("sudo systemctl daemon-reload")
    sshable.cmd("sudo systemctl enable postgres-gateway")
    sshable.cmd("sudo systemctl restart postgres-gateway")
    hop_wait_healthy
  end

  label def wait_healthy
    output = sshable.cmd("curl -fsS --max-time 5 http://127.0.0.1:8453/health || true")
    if output.include?("\"ok\":true")
      # Only once it answers does its name resolve to this host, so a client is
      # never sent to a gateway that cannot serve it yet, and only then does the
      # host count as one an ember can be placed on. (tunnel_pushed_at is the
      # mesh era's name for "ready to serve"; an on-host gateway has no tunnel,
      # so it stands in for the gateway being up.)
      publish_dns
      postgres_gateway_host.update(tunnel_pushed_at: Time.now)
      hop_wait
    end
    nap 5
  end

  label def wait
    when_destroy_set? do
      hop_destroy
    end

    # The wildcard certificate renews every sixty days, and the control plane's
    # address can change; a gateway that only read them at setup would run on
    # the old ones until it was replaced.
    when_reconfigure_set? do
      decr_reconfigure
      hop_setup
    end

    nap 60
  end

  label def destroy
    decr_destroy
    unpublish_dns
    sshable.cmd("sudo systemctl stop postgres-gateway || true")
    postgres_gateway_host.destroy
    pop "gateway host destroyed"
  end

  def vm_host = postgres_gateway_host.vm_host

  def sshable = vm_host.sshable

  def postgres_gateway = postgres_gateway_host.postgres_gateway

  def install_binary
    url = Config.postgres_gateway_binary_url || release_url
    sshable.cmd("sudo curl -fsSL -o :dir/postgres-gateway.tar.gz :url", dir: WORKDIR, url:)
    sshable.cmd("sudo tar -xzf :dir/postgres-gateway.tar.gz -C :dir", dir: WORKDIR)
  end

  def release_url
    tag = Config.postgres_gateway_release_tag
    asset = "postgres-gateway-#{tag.split("/").last}-x86_64-unknown-linux-gnu.tar.gz"
    "https://github.com/ubicloud/postgres-gateway/releases/download/#{tag}/#{asset}"
  end

  # The same wildcard certificate the fleet uses, issued and renewed by the
  # location's load balancer. Waiting for it on first issue is ordinary
  # bring-up, not an error to raise once a minute.
  def write_certificates
    cert = postgres_gateway.load_balancer&.active_cert
    if cert.nil?
      Clog.emit("waiting for the gateway wildcard certificate", {gateway: postgres_gateway.ubid})
      nap 30
    end

    sshable.write_file("#{WORKDIR}/wildcard.crt", cert.cert)
    sshable.write_file("#{WORKDIR}/wildcard.key", OpenSSL::PKey.read(cert.csr_key).to_pem)
    sshable.cmd("sudo chown -R postgres-gateway:postgres-gateway :dir", dir: WORKDIR)
    sshable.cmd("sudo chmod 600 :dir/wildcard.key", dir: WORKDIR)
  end

  def write_unit
    sshable.write_file("/etc/systemd/system/postgres-gateway.service", <<~SERVICE)
      [Unit]
      Description=Postgres Ember gateway
      After=network.target

      [Service]
      Type=simple
      User=postgres-gateway
      Group=postgres-gateway
      Environment=POSTGRES_GATEWAY_TOKEN_SECRET=#{Config.postgres_gateway_token_secret}
      ExecStart=#{WORKDIR}/postgres-gateway \\
        -listen :5432 \\
        -admin-listen 127.0.0.1:8453 \\
        -cert #{WORKDIR}/wildcard.crt \\
        -key #{WORKDIR}/wildcard.key \\
        -control-plane #{Config.postgres_ember_internal_api_url} \\
        -hostname-suffix #{postgres_gateway.hostname_suffix}
      Restart=always
      RestartSec=2
      AmbientCapabilities=CAP_NET_BIND_SERVICE
      NoNewPrivileges=true
      ProtectSystem=strict
      ProtectHome=true
      ReadWritePaths=#{WORKDIR}
      PrivateTmp=true
      RestrictSUIDSGID=yes

      [Install]
      WantedBy=multi-user.target
    SERVICE
  end

  # Point the fleet's wildcard name at this host, so a client reaches the
  # gateway sitting next to its ember. One host per location keeps this a
  # single record; more hosts share the name and a client lands on one of
  # them, which serves its local embers and is the locality the design aims
  # for.
  def wildcard_record = "*.#{postgres_gateway.hostname_suffix}"

  def publish_dns
    zone = postgres_gateway.dns_zone or return
    zone.insert_record(record_name: wildcard_record, type: "A", ttl: 10, data: sshable.host)
  end

  def unpublish_dns
    zone = postgres_gateway.dns_zone or return
    zone.delete_record(record_name: wildcard_record, type: "A", data: sshable.host)
  end
end

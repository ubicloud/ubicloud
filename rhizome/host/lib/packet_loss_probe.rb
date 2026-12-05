# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "../../common/lib/node_exporter_setup"
require "fileutils"
require "json"

class PacketLossProbe
  PEERS_PATH = "/etc/ubicloud-packet-loss-probe.json"
  STATE_PATH = "/var/lib/ubicloud-packet-loss-probe.json"
  PROM_PATH = File.join(NodeExporterSetup::TEXTFILE_DIR, "packet_loss_probe.prom")
  SERVICE_PATH = "/etc/systemd/system/packet-loss-probe.service"
  TIMER_PATH = "/etc/systemd/system/packet-loss-probe.timer"

  PROBES_PER_RUN = 250
  PROBE_INTERVAL = "0.2"
  LOST_CAP = 3

  SENT = "host_packet_loss_probe_sent_total"
  LOST = "host_packet_loss_probe_lost_total"
  UNREACHABLE_RUNS = "host_packet_loss_probe_unreachable_runs_total"

  SERVICE = <<~SERVICE
    [Unit]
    Description=Probe packet loss to peer hosts
    After=network-online.target

    [Service]
    Type=oneshot
    ExecStart=/home/rhizome/host/bin/probe-packet-loss
    TimeoutStartSec=90
  SERVICE

  TIMER = <<~TIMER
    [Unit]
    Description=Schedule packet loss probing

    [Timer]
    OnBootSec=60s
    OnUnitActiveSec=60s
    AccuracySec=1s

    [Install]
    WantedBy=timers.target
  TIMER

  def install(peers)
    NodeExporterSetup.new.configure
    safe_write_to_file(PEERS_PATH, JSON.generate(peers))
    safe_write_to_file(SERVICE_PATH, SERVICE)
    safe_write_to_file(TIMER_PATH, TIMER)
    r "systemctl daemon-reload"
    r "systemctl enable --now packet-loss-probe.timer"
  end

  def uninstall
    if File.exist?(TIMER_PATH)
      r "systemctl disable --now packet-loss-probe.timer"
      r "systemctl stop packet-loss-probe.service"
    end
    FileUtils.rm_f([TIMER_PATH, SERVICE_PATH, PEERS_PATH, STATE_PATH, PROM_PATH])
    r "systemctl daemon-reload"
    r "systemctl", "reset-failed", "packet-loss-probe.*"
  end

  def ping(ip)
    out = r("ping", "-n", "-q", "-c", PROBES_PER_RUN.to_s, "-i", PROBE_INTERVAL, "-W", "1", ip, expect: [0, 1])
    [Integer(out[/(\d+) packets transmitted/, 1]), Integer(out[/(\d+) received/, 1])]
  rescue CommandFail => e
    warn "#{ip}: ping failed: #{e.stderr.strip}"
    nil
  end

  def load_state
    JSON.parse(File.read(STATE_PATH))
  rescue Errno::ENOENT, JSON::ParserError
    {}
  end

  def run
    peers = JSON.parse(File.read(PEERS_PATH))
    state = load_state.slice(*peers.keys)
    threads = peers.map { |name, ip| Thread.new { [name, ping(ip)] } }
    threads.each do |thread|
      name, result = thread.value
      counters = (state[name] ||= {"sent" => 0, "lost" => 0, "unreachable_runs" => 0})
      if result.nil? || result[1].zero?
        counters["unreachable_runs"] += 1
      else
        sent, received = result
        counters["sent"] += sent
        counters["lost"] += [sent - received, LOST_CAP].min
      end
    end
    safe_write_to_file(STATE_PATH, JSON.generate(state))
    safe_write_to_file(PROM_PATH, render(state))
  end

  def render(state)
    render_metric(state, SENT, "sent", "Echo requests sent to the peer.") +
      render_metric(state, LOST, "lost", "Echo requests lost to the peer.") +
      render_metric(state, UNREACHABLE_RUNS, "unreachable_runs", "Probe runs for which the peer sent no replies.")
  end

  def render_metric(state, name, key, help)
    lines = ["# HELP #{name} #{help}", "# TYPE #{name} counter"]
    state.each { |peer, counters| lines << "#{name}{peer=\"#{peer}\"} #{counters.fetch(key)}" }
    lines.join("\n") + "\n"
  end
end

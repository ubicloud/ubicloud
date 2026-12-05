# frozen_string_literal: true

require_relative "../lib/packet_loss_probe"

RSpec.describe PacketLossProbe do
  subject(:probe) { described_class.new }

  let(:calls) { [] }

  describe "#install" do
    it "configures node_exporter, writes the peers and units, and enables the timer" do
      node_exporter = instance_double(NodeExporterSetup)
      expect(NodeExporterSetup).to receive(:new).and_return(node_exporter)
      expect(node_exporter).to receive(:configure) { calls << :configure }
      expect(probe).to receive(:safe_write_to_file).with(described_class::PEERS_PATH, '{"peer1":"10.0.0.1"}') { calls << :peers }
      expect(probe).to receive(:safe_write_to_file).with(described_class::SERVICE_PATH, described_class::SERVICE) { calls << :service }
      expect(probe).to receive(:safe_write_to_file).with(described_class::TIMER_PATH, described_class::TIMER) { calls << :timer }
      expect(probe).to receive(:_run_command).with("systemctl daemon-reload") { calls << :reload }
      expect(probe).to receive(:_run_command).with("systemctl enable --now packet-loss-probe.timer") { calls << :enable }

      probe.install("peer1" => "10.0.0.1")
      expect(calls).to eq [:configure, :peers, :service, :timer, :reload, :enable]
    end
  end

  describe "#uninstall" do
    it "disables and stops the units, removes the files, and reloads systemd" do
      expect(File).to receive(:exist?).with(described_class::TIMER_PATH).and_return(true)
      expect(probe).to receive(:_run_command).with("systemctl disable --now packet-loss-probe.timer") { calls << :disable }
      expect(probe).to receive(:_run_command).with("systemctl stop packet-loss-probe.service") { calls << :stop }
      expect(FileUtils).to receive(:rm_f).with([
        described_class::TIMER_PATH,
        described_class::SERVICE_PATH,
        described_class::PEERS_PATH,
        described_class::STATE_PATH,
        described_class::PROM_PATH,
      ]) { calls << :remove }
      expect(probe).to receive(:_run_command).with("systemctl daemon-reload") { calls << :reload }
      expect(probe).to receive(:_run_command).with("systemctl", "reset-failed", "packet-loss-probe.*") { calls << :reset_failed }

      probe.uninstall
      expect(calls).to eq [:disable, :stop, :remove, :reload, :reset_failed]
    end

    it "removes the files and reloads systemd without touching the units when the timer is not installed" do
      expect(File).to receive(:exist?).with(described_class::TIMER_PATH).and_return(false)
      expect(FileUtils).to receive(:rm_f).with([
        described_class::TIMER_PATH,
        described_class::SERVICE_PATH,
        described_class::PEERS_PATH,
        described_class::STATE_PATH,
        described_class::PROM_PATH,
      ]) { calls << :remove }
      expect(probe).to receive(:_run_command).with("systemctl daemon-reload") { calls << :reload }
      expect(probe).to receive(:_run_command).with("systemctl", "reset-failed", "packet-loss-probe.*") { calls << :reset_failed }

      probe.uninstall
      expect(calls).to eq [:remove, :reload, :reset_failed]
    end
  end

  describe "#ping" do
    it "sends the exact probe and parses the sent and received counts" do
      expect(probe).to receive(:_run_command)
        .with("ping", "-n", "-q", "-c", "250", "-i", "0.2", "-W", "1", "10.0.0.1", expect: [0, 1])
        .and_return("250 packets transmitted, 249 received, 0.4% packet loss, time 49800ms\n")

      expect(probe.ping("10.0.0.1")).to eq [250, 249]
    end

    it "warns and is nil when ping fails" do
      expect(probe).to receive(:_run_command)
        .with("ping", "-n", "-q", "-c", "250", "-i", "0.2", "-W", "1", "10.0.0.1", expect: [0, 1])
        .and_raise(CommandFail.new("command failed", "", "ping: connect: Network is unreachable\n"))

      expect { expect(probe.ping("10.0.0.1")).to be_nil }
        .to output("10.0.0.1: ping failed: ping: connect: Network is unreachable\n").to_stderr
    end
  end

  describe "#load_state" do
    it "reads the counters file" do
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return('{"peer1":{"sent":1,"lost":0,"unreachable_runs":0}}')

      expect(probe.load_state).to eq({"peer1" => {"sent" => 1, "lost" => 0, "unreachable_runs" => 0}})
    end

    it "is empty when the file is missing" do
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_raise(Errno::ENOENT)

      expect(probe.load_state).to eq({})
    end

    it "is empty when the file is corrupt" do
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return("{")

      expect(probe.load_state).to eq({})
    end
  end

  describe "#run" do
    let(:peers) { {} }
    let(:pings) { {} }
    let(:mutex) { Mutex.new }
    let(:commands) { [] }

    before do
      allow(File).to receive(:read).with(described_class::PEERS_PATH) { peers.to_json }
      allow(File).to receive(:read).with(described_class::STATE_PATH).and_return("{}")
      allow(probe).to receive(:_run_command) do |*command, **kw|
        mutex.synchronize do
          commands << command
          expect(kw).to eq(expect: [0, 1])
          output = pings.fetch(command.last)
          raise output if output.is_a?(CommandFail)
          output
        end
      end
    end

    def ping_output(received)
      "250 packets transmitted, #{received} received, #{100 - received * 100 / 250}% packet loss, time 49800ms\n"
    end

    def expect_writes(state, prom)
      expect(probe).to receive(:safe_write_to_file).with(described_class::STATE_PATH, state) { calls << :state }
      expect(probe).to receive(:safe_write_to_file).with(described_class::PROM_PATH, prom) { calls << :prom }
    end

    it "starts from an empty state and writes the exact counters and prom text" do
      peers.merge!("peer1" => "10.0.0.1", "peer2" => "10.0.0.2")
      pings.merge!("10.0.0.1" => ping_output(250), "10.0.0.2" => ping_output(248))
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_raise(Errno::ENOENT)
      expect_writes('{"peer1":{"sent":250,"lost":0,"unreachable_runs":0},"peer2":{"sent":250,"lost":2,"unreachable_runs":0}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="peer1"} 250
        host_packet_loss_probe_sent_total{peer="peer2"} 250
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="peer1"} 0
        host_packet_loss_probe_lost_total{peer="peer2"} 2
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="peer1"} 0
        host_packet_loss_probe_unreachable_runs_total{peer="peer2"} 0
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
      expect(commands).to contain_exactly(
        ["ping", "-n", "-q", "-c", "250", "-i", "0.2", "-W", "1", "10.0.0.1"],
        ["ping", "-n", "-q", "-c", "250", "-i", "0.2", "-W", "1", "10.0.0.2"],
      )
    end

    it "accumulates onto existing counters and adds at most three lost probes per run" do
      peers["peer1"] = "10.0.0.1"
      pings["10.0.0.1"] = ping_output(210)
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return('{"peer1":{"sent":1000,"lost":10,"unreachable_runs":0}}')
      expect_writes('{"peer1":{"sent":1250,"lost":13,"unreachable_runs":0}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="peer1"} 1250
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="peer1"} 13
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="peer1"} 0
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end

    it "counts a run with no replies as unreachable only" do
      peers["peer1"] = "10.0.0.1"
      pings["10.0.0.1"] = ping_output(0)
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return('{"peer1":{"sent":1000,"lost":10,"unreachable_runs":2}}')
      expect_writes('{"peer1":{"sent":1000,"lost":10,"unreachable_runs":3}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="peer1"} 1000
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="peer1"} 10
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="peer1"} 3
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end

    it "counts a failed ping as unreachable only" do
      peers["peer1"] = "10.0.0.1"
      pings["10.0.0.1"] = CommandFail.new("command failed", "", "")
      expect(probe).to receive(:warn).with("10.0.0.1: ping failed: ")
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return('{"peer1":{"sent":1000,"lost":10,"unreachable_runs":2}}')
      expect_writes('{"peer1":{"sent":1000,"lost":10,"unreachable_runs":3}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="peer1"} 1000
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="peer1"} 10
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="peer1"} 3
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end

    it "drops a peer that left the peers file and starts a new peer at zero" do
      peers["new"] = "10.0.0.3"
      pings["10.0.0.3"] = ping_output(250)
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return('{"old":{"sent":100,"lost":1,"unreachable_runs":2}}')
      expect_writes('{"new":{"sent":250,"lost":0,"unreachable_runs":0}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="new"} 250
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="new"} 0
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="new"} 0
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end

    it "treats a corrupt state file as empty" do
      peers["peer1"] = "10.0.0.1"
      pings["10.0.0.1"] = ping_output(249)
      expect(File).to receive(:read).with(described_class::STATE_PATH).and_return("{")
      expect_writes('{"peer1":{"sent":250,"lost":1,"unreachable_runs":0}}', <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        host_packet_loss_probe_sent_total{peer="peer1"} 250
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        host_packet_loss_probe_lost_total{peer="peer1"} 1
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
        host_packet_loss_probe_unreachable_runs_total{peer="peer1"} 0
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end

    it "writes an empty state and only the metric headers with no peers" do
      expect_writes("{}", <<~PROM)
        # HELP host_packet_loss_probe_sent_total Echo requests sent to the peer.
        # TYPE host_packet_loss_probe_sent_total counter
        # HELP host_packet_loss_probe_lost_total Echo requests lost to the peer.
        # TYPE host_packet_loss_probe_lost_total counter
        # HELP host_packet_loss_probe_unreachable_runs_total Probe runs for which the peer sent no replies.
        # TYPE host_packet_loss_probe_unreachable_runs_total counter
      PROM

      probe.run
      expect(calls).to eq [:state, :prom]
    end
  end
end

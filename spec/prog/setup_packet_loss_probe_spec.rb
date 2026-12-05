# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupPacketLossProbe do
  subject(:splp) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable" => enable}], prog: "SetupPacketLossProbe"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("10.0.0.1").subject.update(allocation_state: "accepting", data_center: "dc1") }
  let(:peer1) { Prog::Vm::HostNexus.assemble("10.0.0.2").subject.update(allocation_state: "accepting", data_center: "dc2") }
  let(:peer2) { Prog::Vm::HostNexus.assemble("10.0.0.3").subject.update(allocation_state: "accepting", data_center: "dc3") }
  let(:page_tag_parts) { ["PacketLossProbeFailed", vmh.id] }
  let(:enable) { true }

  def ssh_error(stderr)
    Sshable::SshError.new("setup-packet-loss-probe", "", stderr, 1, nil)
  end

  describe "#start" do
    context "when enabling" do
      it "installs the peers under a deadline, then records them" do
        peers = {peer1.ubid => "10.0.0.2", peer2.ubid => "10.0.0.3"}
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: peers.to_json) do
          expect(vmh.reload.packet_loss_probe_peer_ids).to be_nil
        end

        expect { splp.start }.to exit({"msg" => "packet loss probe installed"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to eq [peer1.id, peer2.id]
      end

      it "installs no peers on a single host" do
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")

        expect { splp.start }.to exit({"msg" => "packet loss probe installed"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to eq []
      end

      it "pages and leaves the column alone when the install fails" do
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")
          .and_raise(ssh_error("probe-packet-loss: No such file or directory"))

        expect { splp.start }.to exit({"msg" => "packet loss probe install failed"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to be_nil
        page = Page.from_tag_parts(*page_tag_parts)
        expect(page.summary).to eq("#{vmh.ubid} could not install the packet loss probe")
        expect(page.details["stderr"]).to eq("probe-packet-loss: No such file or directory")
      end

      it "exits without recording anything when the host is unreachable" do
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")
          .and_raise(Errno::ECONNREFUSED)
        expect(Clog).to receive(:emit).with(
          "packet loss probe install skipped because the host is unreachable",
          {packet_loss_probe_unreachable: {vm_host: vmh.ubid, action: "install", error: hash_including(exception: hash_including(class: "Errno::ECONNREFUSED"))}},
        ).and_call_original

        expect { splp.start }.to exit({"msg" => "packet loss probe install skipped, host unreachable"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to be_nil
        expect(Page.from_tag_parts(*page_tag_parts)).to be_nil
      end

      it "keeps only the end of a long error in the page" do
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")
          .and_raise(ssh_error("x" * 1000 + "y" * 2000))

        expect { splp.start }.to exit({"msg" => "packet loss probe install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("y" * 2000)
      end

      it "resolves an earlier failure page once the install succeeds" do
        page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")

        expect { splp.start }.to exit({"msg" => "packet loss probe installed"})
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
    end

    context "when the host is unprepared" do
      let(:vmh) { Prog::Vm::HostNexus.assemble("10.0.0.1").subject }

      it "installs an empty peer list and records it" do
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe install", stdin: "{}")

        expect { splp.start }.to exit({"msg" => "packet loss probe installed"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to eq []
      end
    end

    context "when disabling" do
      let(:enable) { false }

      it "uninstalls the probe and clears the peers" do
        vmh.update(packet_loss_probe_peer_ids: Sequel.pg_array([peer1.id], :uuid))
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe uninstall", stdin: nil)

        expect { splp.start }.to exit({"msg" => "packet loss probe uninstalled"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to be_nil
      end

      it "exits without clearing the peers when the host is unreachable" do
        vmh.update(packet_loss_probe_peer_ids: Sequel.pg_array([peer1.id], :uuid))
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe uninstall", stdin: nil)
          .and_raise(Net::SSH::Disconnect)

        expect { splp.start }.to exit({"msg" => "packet loss probe uninstall skipped, host unreachable"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to eq [peer1.id]
      end

      it "pages and leaves the peers when the uninstall fails" do
        vmh.update(packet_loss_probe_peer_ids: Sequel.pg_array([peer1.id], :uuid))
        expect(splp.sshable).to receive(:_cmd).with("sudo host/bin/setup-packet-loss-probe uninstall", stdin: nil)
          .and_raise(ssh_error("systemctl: not found"))

        expect { splp.start }.to exit({"msg" => "packet loss probe uninstall failed"})
        expect(vmh.reload.packet_loss_probe_peer_ids).to eq [peer1.id]
        expect(Page.from_tag_parts(*page_tag_parts).summary).to eq("#{vmh.ubid} could not uninstall the packet loss probe")
      end
    end
  end
end

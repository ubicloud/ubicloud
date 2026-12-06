# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupSshdConfig do
  subject(:nx) {
    described_class.new(Strand.create_with_id(sshable, prog: "SetupSshdConfig", label: "start", stack: [
      {"subject_id" => sshable.id, "link" => ["BootstrapRhizome", "finish"]},
      {"target_folder" => "host"},
    ]))
  }

  let(:sshable) { Sshable.create(host: "192.168.1.100", raw_private_key_1: SshKey.generate.keypair) }

  describe "#install_rhizome" do
    subject(:nx) {
      described_class.new(Strand.create(prog: "SetupSshdConfig", label: "install_rhizome", stack: [{"subject_id" => sshable.id, "target_folder" => "postgres"}]))
    }

    it "installs rhizome before running the script" do
      expect { nx.install_rhizome }.to hop("start", "InstallRhizome") { |hop|
        stack = hop.strand_update_args[:stack]
        expect(stack.first).to include("subject_id" => sshable.id, "target_folder" => "postgres", "link" => ["SetupSshdConfig", "start"])
        expect(stack[1]["deadline_at"]).not_to be_nil
        expect(stack[1]["deadline_message"]).to eq("configure sshd on #{UBID.to_ubid(sshable.id)}")
      }
    end

    it "pops when the sshable is gone" do
      sshable.destroy

      expect { nx.install_rhizome }.to exit({"msg" => "sshable is gone"})
    end
  end

  describe "#start" do
    it "registers a deadline naming the machine and hops to apply_config" do
      expect(nx.sshable).not_to receive(:_cmd)

      expect { nx.start }.to hop("apply_config")
      expect(nx.deadline_at).not_to be_nil
      expect(nx.deadline_message).to eq("configure sshd on #{UBID.to_ubid(sshable.id)}")
    end
  end

  describe "#apply_config" do
    it "runs the script and hops to verify" do
      expect(nx.sshable).to receive(:_cmd).with("sudo common/bin/setup-sshd-config")

      expect { nx.apply_config }.to hop("verify")
    end

    it "propagates a failing script" do
      error = Sshable::SshError.new("sudo common/bin/setup-sshd-config", "", "failed", 1, nil)
      expect(nx.sshable).to receive(:_cmd).with("sudo common/bin/setup-sshd-config").and_raise(error)

      expect { nx.apply_config }.to raise_error(Sshable::SshError)
    end
  end

  describe "#verify" do
    let(:session) { Net::SSH::Connection::Session.allocate }

    it "checks a fresh connection and returns to the caller" do
      expect(Net::SSH).to receive(:start).with("192.168.1.100", "rhizome", hash_including(verify_host_key: :accept_new)).and_yield(session)
      expect(nx.sshable).to receive(:_cmd).with("true", session:)

      expect { nx.verify }.to hop("finish", "BootstrapRhizome")
    end

    it "exits when it has no parent" do
      budded = described_class.new(Strand.create(prog: "SetupSshdConfig", label: "verify", stack: [{"subject_id" => sshable.id}]))
      expect(Net::SSH).to receive(:start).with("192.168.1.100", "rhizome", hash_including(verify_host_key: :accept_new)).and_yield(session)
      expect(budded.sshable).to receive(:_cmd).with("true", session:)

      expect { budded.verify }.to exit({"msg" => "configured sshd"})
    end

    it "raises when the fresh connection fails" do
      expect(Net::SSH).to receive(:start).and_raise(Errno::ECONNREFUSED)

      expect { nx.verify }.to raise_error(Errno::ECONNREFUSED)
    end
  end

  describe "#before_run" do
    it "exits when the destroy semaphore is set" do
      strand = Strand.create(prog: "SetupSshdConfig", label: "apply_config", stack: [{"subject_id" => sshable.id}])
      Semaphore.incr(strand.id, "destroy")

      expect { described_class.new(strand).before_run }.to exit({"msg" => "exiting early due to destroy semaphore"})
    end
  end
end

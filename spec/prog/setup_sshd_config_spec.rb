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

  describe "#transaction_around_run?" do
    it "is false" do
      expect(nx.transaction_around_run?).to be false
    end
  end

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

    it "checks a fresh connection and hops to record_host_keys" do
      expect(Net::SSH).to receive(:start).with("192.168.1.100", "rhizome", hash_including(verify_host_key: :accept_new)).and_yield(session)
      expect(nx.sshable).to receive(:_cmd).with("true", session:)

      expect { nx.verify }.to hop("record_host_keys")
    end

    it "raises when the fresh connection fails" do
      expect(Net::SSH).to receive(:start).and_raise(Errno::ECONNREFUSED)

      expect { nx.verify }.to raise_error(Errno::ECONNREFUSED)
    end
  end

  describe "#record_host_keys" do
    let(:known) { SshKey.new(Ed25519::SigningKey.generate).public_key }

    it "records a host key the machine proves and returns to the caller" do
      sshable.update(host_keys: [known])
      known_blob = known.split(" ")[1].unpack1("m")
      p384 = OpenSSL::PKey::EC.generate("secp384r1")
      p384_str = "#{p384.ssh_type} #{[p384.to_blob].pack("m0")}"
      data = Net::SSH::Buffer.from(:string, "hostkeys-prove-00@openssh.com", :string, "test-session-id", :string, p384.to_blob).to_s
      signature = Net::SSH::Buffer.from(:string, p384.ssh_type, :string, p384.ssh_do_sign(data)).to_s
      requests = expect_host_keys_session([known_blob, p384.to_blob], [true, Net::SSH::Buffer.from(:string, signature)])

      expect { nx.record_host_keys }.to hop("finish", "BootstrapRhizome")
      expect(requests).to eq [["keepalive@openssh.com"], ["hostkeys-prove-00@openssh.com", :string, p384.to_blob]]
      expect(sshable.reload.host_keys).to eq [known, p384_str]
    end

    it "logs an SSH error and still exits" do
      sshable.update(host_keys: [known])
      budded = described_class.new(Strand.create(prog: "SetupSshdConfig", label: "record_host_keys", stack: [{"subject_id" => sshable.id}]))
      expect(Net::SSH).to receive(:start).and_raise(Net::SSH::Timeout, "Timeout, server 192.168.1.100 not responding.")
      expect(Clog).to receive(:emit).with("unable to check for new host keys", hash_including(
        sshable_check_for_new_host_keys_failure: {ubid: sshable.ubid},
        exception: hash_including(class: "Net::SSH::Timeout"),
      )).and_call_original

      expect { budded.record_host_keys }.to exit({"msg" => "configured sshd"})
      expect(sshable.reload.host_keys).to eq [known]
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

# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::RolloutSshdConfig do
  subject(:nx) { described_class.new(st) }

  let(:sshable1) { Sshable.create(host: "192.168.1.101") }
  let(:sshable2) { Sshable.create(host: "192.168.1.102") }
  let(:sshable3) { Sshable.create(host: "192.168.1.103") }
  let(:sshables) { [sshable1, sshable2, sshable3] }
  let(:sshable_ids) { sshables.map(&:id) }
  let(:st) {
    sshables
    described_class.assemble(target_folder: "postgres", sshable_ids:, concurrency: 2)
  }

  def create_child(sshable, exitval: nil, lease: nil)
    Strand.create(
      parent_id: st.id,
      prog: "SetupSshdConfig",
      label: "install_rhizome",
      stack: [{"subject_id" => sshable.id, "target_folder" => "postgres"}],
      **({exitval: Sequel.pg_jsonb_wrap(exitval)} if exitval),
      **({lease:} if lease),
    )
  end

  describe ".assemble" do
    it "creates a wait strand with the target folder, ids, and concurrency" do
      expect(st.label).to eq("wait")
      expect(st.prog).to eq("RolloutSshdConfig")
      expect(st.stack).to eq([{
        "target_folder" => "postgres",
        "concurrency" => 2,
        "remaining" => sshable_ids,
        "completed" => [],
        "started_by" => nil,
      }])
    end

    it "removes duplicate ids and records who started the rollout" do
      sshables
      strand = described_class.assemble(target_folder: "postgres", sshable_ids: [sshable1.id, sshable1.id, sshable2.id], concurrency: 1, started_by: "admin")

      expect(strand.stack.first["remaining"]).to eq([sshable1.id, sshable2.id])
      expect(strand.stack.first["started_by"]).to eq("admin")
    end

    it "fails for a zero concurrency and creates no strand" do
      sshables
      expect {
        described_class.assemble(target_folder: "postgres", sshable_ids:, concurrency: 0)
      }.to raise_error(RuntimeError, "concurrency must be a positive integer")
      expect(Strand.where(prog: "RolloutSshdConfig").count).to eq(0)
    end

    it "fails for a non-integer concurrency and creates no strand" do
      sshables
      expect {
        described_class.assemble(target_folder: "postgres", sshable_ids:, concurrency: "2")
      }.to raise_error(RuntimeError, "concurrency must be a positive integer")
      expect(Strand.where(prog: "RolloutSshdConfig").count).to eq(0)
    end

    it "fails for an unknown id and creates no strand" do
      sshables
      expect {
        described_class.assemble(target_folder: "postgres", sshable_ids: sshable_ids + [Sshable.generate_uuid], concurrency: 1)
      }.to raise_error(RuntimeError, "sshable_ids must be ids of existing sshables other than GitHub runners")
      expect(Strand.where(prog: "RolloutSshdConfig").count).to eq(0)
    end

    it "fails for a GitHub runner sshable" do
      runner = Sshable.create(host: "192.168.1.104", unix_user: "runneradmin")
      expect {
        described_class.assemble(target_folder: "postgres", sshable_ids: [sshable1.id, runner.id], concurrency: 1)
      }.to raise_error(RuntimeError, "sshable_ids must be ids of existing sshables other than GitHub runners")
    end

    it "fails when a recorded rhizome folder does not match" do
      RhizomeInstallation.create_with_id(sshable1, folder: "host", commit: "c", digest: "d")
      expect {
        described_class.assemble(target_folder: "postgres", sshable_ids: [sshable1.id], concurrency: 1)
      }.to raise_error(RuntimeError, "sshable_ids include a machine whose rhizome folder is not postgres")
    end

    it "accepts a recorded rhizome folder that matches" do
      RhizomeInstallation.create_with_id(sshable1, folder: "postgres", commit: "c", digest: "d")
      strand = described_class.assemble(target_folder: "postgres", sshable_ids: [sshable1.id], concurrency: 1)

      expect(strand.stack.first["remaining"]).to eq([sshable1.id])
    end
  end

  describe "#wait" do
    it "launches children up to the concurrency limit" do
      expect { nx.wait }.to nap(15)
      st.save_changes

      children = st.children_dataset.all
      expect(children.length).to eq(2)
      expect(children.map(&:prog)).to eq(["SetupSshdConfig", "SetupSshdConfig"])
      expect(children.map(&:label)).to eq(["install_rhizome", "install_rhizome"])
      expect(children.map { it.stack.first }).to contain_exactly(
        {"subject_id" => sshable1.id, "target_folder" => "postgres"},
        {"subject_id" => sshable2.id, "target_folder" => "postgres"},
      )
      expect(st.reload.stack.first["remaining"]).to eq([sshable3.id])
    end

    it "counts an active child against the concurrency limit" do
      create_child(sshable1, lease: Time.now + 100)
      refresh_frame(nx, new_values: {"remaining" => [sshable2.id, sshable3.id]})

      expect { nx.wait }.to nap(15)
      st.save_changes

      expect(st.children_dataset.count).to eq(2)
      expect(st.reload.stack.first["remaining"]).to eq([sshable3.id])
    end

    it "records a finished child and backfills its slot" do
      child = create_child(sshable1, exitval: {"msg" => "configured sshd"})
      refresh_frame(nx, new_values: {"remaining" => [sshable2.id, sshable3.id]})

      expect { nx.wait }.to nap(15)
      st.save_changes
      frame = st.reload.stack.first

      expect(frame["completed"]).to eq([sshable1.id])
      expect(Strand[child.id]).to be_nil
      expect(st.children_dataset.all.map { it.stack.first["subject_id"] }).to contain_exactly(sshable2.id, sshable3.id)
      expect(frame["remaining"]).to eq([])
    end

    it "does not record a child that exited without configuring sshd" do
      child = create_child(sshable1, exitval: {"msg" => "sshable is gone"})
      refresh_frame(nx, new_values: {"remaining" => [sshable2.id, sshable3.id]})

      expect { nx.wait }.to nap(15)
      st.save_changes
      frame = st.reload.stack.first

      expect(frame["completed"]).to eq([])
      expect(Strand[child.id]).to be_nil
      expect(st.children_dataset.all.map { it.stack.first["subject_id"] }).to contain_exactly(sshable2.id, sshable3.id)
      expect(frame["remaining"]).to eq([])
    end

    it "pops when everything is done" do
      refresh_frame(nx, new_values: {"remaining" => []})

      expect { nx.wait }.to exit({"msg" => "rollout completed"})
    end

    it "naps while an active child remains with nothing left to launch" do
      create_child(sshable1, lease: Time.now + 100)
      refresh_frame(nx, new_values: {"remaining" => []})

      expect { nx.wait }.to nap(15)
    end

    it "reaps finished children but launches nothing while paused" do
      child = create_child(sshable3, exitval: {"msg" => "configured sshd"})
      refresh_frame(nx, new_values: {"remaining" => [sshable1.id, sshable2.id]})
      nx.incr_pause

      expect { nx.wait }.to nap(60 * 60)
      st.save_changes
      frame = st.reload.stack.first

      expect(frame["completed"]).to eq([sshable3.id])
      expect(Strand[child.id]).to be_nil
      expect(st.children_dataset.count).to eq(0)
      expect(frame["remaining"]).to eq([sshable1.id, sshable2.id])
    end
  end

  describe "#destroy" do
    it "pops when there are no children" do
      expect { nx.destroy }.to exit({"msg" => "rollout cancelled"})
    end

    it "signals the children to destroy and waits for them" do
      child = create_child(sshable1, lease: Time.now + 100)

      expect { nx.destroy }.to nap(Strand::REAP_NAP)

      expect(Semaphore.where(strand_id: child.id, name: "destroy").count).to eq(1)
    end
  end

  describe "#before_run" do
    it "hops to destroy when the destroy semaphore is set" do
      Semaphore.incr(st.id, "destroy")

      expect { described_class.new(st).before_run }.to hop("destroy")
    end
  end
end

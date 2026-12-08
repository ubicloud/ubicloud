# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::RolloutSystemdUnitDirRepair do
  subject(:nx) { described_class.new(st) }

  let(:hosts) {
    Array.new(3) { create_vm_host(location_id: Location::GITHUB_RUNNERS_ID, created_at: Time.utc(2026, 1, it + 1)) }
  }
  let(:host_ids) { hosts.map(&:id) }
  let(:st) { described_class.assemble(vm_host_ids: host_ids, concurrency: 2) }

  def frame
    nx.strand.stack.first.slice("todo", "in_progress", "repaired", "skipped", "failed")
  end

  def children
    st.children_dataset.all.map { [it.prog, it.stack.first["subject_id"]] }
  end

  def create_exited_child(host, msg)
    Strand.create(prog: "RepairSystemdUnitDir", label: "repair", parent_id: st.id, stack: [{"subject_id" => host.id}], exitval: Sequel.pg_jsonb_wrap({"msg" => msg}))
  end

  def expect_emit(host, msg)
    expect(Clog).to receive(:emit).with("systemd unit dir repair finished", {systemd_unit_dir_repair: {vm_host_ubid: host.ubid, result: msg}}).and_call_original
  end

  describe ".assemble" do
    it "targets all runner hosts in creation order by default" do
      hosts
      create_vm_host(location_id: Location::HETZNER_FSN1_ID)
      st = described_class.assemble(concurrency: 3, started_by: "admin")
      expect(st.prog).to eq("RolloutSystemdUnitDirRepair")
      expect(st.label).to eq("wait")
      expect(st.stack).to eq([{
        "todo" => host_ids,
        "in_progress" => [],
        "repaired" => {},
        "skipped" => [],
        "failed" => {},
        "concurrency" => 3,
        "started_by" => "admin",
      }])
    end

    it "targets only the given hosts" do
      st = described_class.assemble(vm_host_ids: [host_ids[2], host_ids[0], host_ids[2]], concurrency: 1)
      expect(st.stack.first["todo"]).to eq([host_ids[0], host_ids[2]])
    end

    it "fails when a given host is not a runner host" do
      other = create_vm_host(location_id: Location::HETZNER_FSN1_ID)
      expect { described_class.assemble(vm_host_ids: [host_ids[0], other.id], concurrency: 1) }.to raise_error(RuntimeError, "vm_host_ids must be ids of runner hosts")
    end
  end

  describe "#wait" do
    it "starts a repair on up to concurrency hosts" do
      expect { nx.wait }.to nap(60)
      expect(children).to contain_exactly(["RepairSystemdUnitDir", host_ids[0]], ["RepairSystemdUnitDir", host_ids[1]])
      expect(frame).to eq({"todo" => [host_ids[2]], "in_progress" => host_ids[0, 2], "repaired" => {}, "skipped" => [], "failed" => {}})
    end

    it "starts no repairs while paused" do
      nx.incr_pause
      expect { nx.wait }.to nap(60)
      expect(children).to eq([])
      expect(frame["todo"]).to eq(host_ids)
    end

    it "records the results of finished repairs and starts the next host" do
      refresh_frame(nx, new_values: {"todo" => [host_ids[2]], "in_progress" => host_ids[0, 2]})
      create_exited_child(hosts[0], "repaired: small")
      create_exited_child(hosts[1], "no leak")
      expect_emit(hosts[0], "repaired: small")
      expect_emit(hosts[1], "no leak")
      expect { nx.wait }.to nap(60)
      expect(children).to eq([["RepairSystemdUnitDir", host_ids[2]]])
      expect(frame).to eq({"todo" => [], "in_progress" => [host_ids[2]], "repaired" => {host_ids[0] => "repaired: small"}, "skipped" => [host_ids[1]], "failed" => {}})
      expect(nx.pause_set?).to be false
      expect(Page.count).to eq(0)
    end

    it "records a failed repair and pauses" do
      refresh_frame(nx, new_values: {"todo" => [host_ids[2]], "in_progress" => [host_ids[0]]})
      create_exited_child(hosts[0], "repair failed: stale VM units")
      expect_emit(hosts[0], "repair failed: stale VM units")
      expect { nx.wait }.to nap(60)
      expect(children).to eq([])
      expect(frame).to eq({"todo" => [host_ids[2]], "in_progress" => [], "repaired" => {}, "skipped" => [], "failed" => {host_ids[0] => "repair failed: stale VM units"}})
      expect(Semaphore.where(strand_id: st.id, name: "pause").count).to eq(1)
      page = Page.first(tag: Page.generate_tag(["SystemdUnitDirRepairFailed", st.id, host_ids[0]]))
      expect(page.summary).to eq("#{hosts[0].ubid} failed in systemd unit dir repair: repair failed: stale VM units")
      expect(page.severity).to eq("warning")
      expect(page.resource_id).to eq(host_ids[0])
    end

    it "does not pause twice" do
      refresh_frame(nx, new_values: {"in_progress" => [host_ids[0]]})
      nx.incr_pause
      create_exited_child(hosts[0], "repair failed: unit is NotStarted")
      expect_emit(hosts[0], "repair failed: unit is NotStarted")
      expect { nx.wait }.to nap(60)
      expect(Semaphore.where(strand_id: st.id, name: "pause").count).to eq(1)
    end

    it "waits for running repairs" do
      refresh_frame(nx, new_values: {"todo" => [], "in_progress" => [host_ids[0]]})
      Strand.create(prog: "RepairSystemdUnitDir", label: "repair", parent_id: st.id, stack: [{"subject_id" => host_ids[0]}], lease: Time.now + 100)
      expect { nx.wait }.to nap(60)
      expect(frame["in_progress"]).to eq([host_ids[0]])
    end

    it "exits when all hosts are done" do
      refresh_frame(nx, new_values: {"todo" => [], "in_progress" => [host_ids[0]]})
      create_exited_child(hosts[0], "repaired: small")
      expect_emit(hosts[0], "repaired: small")
      expect { nx.wait }.to exit({"msg" => "rollout finished"})
    end

    it "cancels running repairs and drops the remaining hosts when destroyed" do
      refresh_frame(nx, new_values: {"todo" => [host_ids[2]], "in_progress" => host_ids[0, 2]})
      child = Strand.create(prog: "RepairSystemdUnitDir", label: "wait_drained", parent_id: st.id, stack: [{"subject_id" => host_ids[0]}], lease: Time.now + 100)
      create_exited_child(hosts[1], "cancelled")
      expect_emit(hosts[1], "cancelled")
      nx.incr_destroy
      expect { nx.wait }.to nap(60)
      expect(Semaphore.where(strand_id: child.id, name: "cancel").count).to eq(1)
      expect(Semaphore.where(strand_id: st.id, name: "destroy").count).to eq(0)
      expect(frame).to eq({"todo" => [], "in_progress" => [host_ids[0]], "repaired" => {}, "skipped" => [], "failed" => {}})
    end
  end
end

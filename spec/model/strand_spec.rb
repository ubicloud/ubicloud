# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Strand do
  let(:st) {
    described_class.new(id: described_class.generate_uuid,
      prog: "Test",
      label: "start")
  }

  describe "deleted records" do
    it "does not keep a deleted record for a nexus strand, whose resource is kept in its own right" do
      st = described_class.create(prog: "Vm::Nexus", label: "start")
      expect { st.destroy }.not_to change { DeletedRecord.where(model_name: "Strand").count }
    end

    it "keeps one for an operational strand, the only trace that it ran" do
      st = described_class.create(prog: "RolloutBootImage", label: "start")
      expect { st.destroy }.to change { DeletedRecord.where(model_name: "Strand").count }.by(1)
    end

    it "does not keep one for a strand listed as adding nothing to its resource" do
      st = described_class.create(prog: "LearnHypervisor", label: "start")
      expect { st.destroy }.not_to change { DeletedRecord.where(model_name: "Strand").count }
    end
  end

  context "when leasing" do
    it "can take a lease only if one is not already taken" do
      st.save_changes
      did_it = st.take_lease_and_reload {
        expect(st.take_lease_and_reload {
                 :never_happens
               }).to be false

        :did_it
      }
      expect(did_it).to be :did_it
    end

    it "create_with_id raises if given a nil id" do
      expect { described_class.create_with_id(nil, prog: "Prog::Base", label: "start") }.to raise_error(RuntimeError)
    end

    it "create_with_id caches the given model object as the subject" do
      project = Project.create(name: "test")
      strand = described_class.create_with_id(project, prog: "Test", label: "start")
      expect(strand.id).to eq project.id
      expect(strand.subject).to equal project
      expect(project.associations[:strand]).to equal strand
      project.destroy
      expect(strand.subject).to equal project
    end

    it "create_with_id does not cache a subject when given an id" do
      project = Project.create(name: "test")
      strand = described_class.create_with_id(project.id, prog: "Test", label: "start")
      expect(strand.id).to eq project.id
      expect(strand.subject).to eq project
      expect(strand.subject).not_to equal project
      expect(project.associations).not_to include(:strand)
    end

    it "create_with_id does not cache the given model object as the subject if its ubid is for a different class" do
      project = Project.create_with_id(Vm.generate_uuid, name: "test")
      strand = described_class.create_with_id(project, prog: "Test", label: "start")
      expect(strand.id).to eq project.id
      expect(strand.subject).to be_nil
      expect(project.associations).not_to include(:strand)
    end

    it "clears cached instance state" do
      st.save_changes
      st.set(label: "smoke_test_0")
      st.associations[:parent] = st
      st2 = st.subject
      expect(st.subject).to equal st2
      expect(st.changed_columns).not_to be_empty
      st.take_lease_and_reload {
        expect(st.label).to eq "start"
        expect(st.changed_columns).to be_empty
        expect(st.associations).to be_empty
        expect(st.subject.id).to eq st.id
        expect(st.subject).not_to equal st2
      }
    end

    it "does an integrity check that deleted records are gone" do
      st.label = "hop_exit"
      st.save_changes
      expect(st).to receive(:exists?).and_return(true)
      expect { st.run }.to raise_error RuntimeError, "BUG: strand with @deleted set still exists in the database"
    end

    it "does an integrity check that the lease was modified as expected" do
      st.label = "napper"
      st.save_changes
      expect(st).to receive(:unsynchronized_run) do
        st.this.update(lease: Sequel[:lease] + Sequel.cast("1 second", :interval))
      end
      expect(Clog).to receive(:emit).with("lease violated data", instance_of(Hash)).and_call_original
      expect { st.run }.to raise_error RuntimeError, "BUG: lease violated"
    end
  end

  it "can load a prog" do
    expect(st.load).to be_instance_of Prog::Test
  end

  it "can hop" do
    st.update(label: "hop_entry")
    expect {
      st.run
    }.to change(st, :label).from("hop_entry").to("hop_exit")
  end

  it "records the label transition time with subsecond precision on hop" do
    st.update(label: "hop_entry")
    st.run
    expect(st.stack[0]["last_label_changed_at"]).to match(/\.\d{6} /)
  end

  it "rejects prog names that are not in the right module" do
    expect {
      described_class.prog_verify(Object)
    }.to raise_error RuntimeError, "BUG: prog must be in Prog module"
  end

  it "crashes if a label does not provide flow control" do
    expect {
      st.unsynchronized_run
    }.to raise_error RuntimeError, "BUG: Prog Test#start did not provide flow control"
  end

  it "can run labels consecutively if a deadline is not reached" do
    st.label = "hop_entry"
    st.save_changes
    expect {
      st.run(10)
    }.to change { [st.label, st.exitval] }.from(["hop_entry", nil]).to(["hop_exit", {msg: "hop finished"}])
  end

  describe "#run!" do
    it "returns the result of running the strand if it is not a reap nap" do
      st = described_class.create(prog: "Test", label: "napper")
      ret = st.run!
      expect(ret).to be_a(Prog::Base::Nap)
      expect(ret.seconds).to eq 123
    end

    it "returns the result of running the strand if it does not nap" do
      st = described_class.create(prog: "Test", label: "hop_entry")
      expect(st.run!).to be_a(Prog::Base::Hop)
    end

    it "runs the earliest scheduled child that can be leased if the strand naps waiting for children" do
      parent = described_class.create(prog: "Test", label: "reaper")
      described_class.create(parent_id: parent.id, prog: "Test", label: "napper", schedule: Time.now - 20, lease: Time.now + 10)
      child = described_class.create(parent_id: parent.id, prog: "Test", label: "popper", schedule: Time.now - 10)
      later_child = described_class.create(parent_id: parent.id, prog: "Test", label: "napper", schedule: Time.now - 5)

      nap, child_res, ran = parent.run!
      expect(nap).to be_a(Prog::Base::Nap)
      expect(nap.seconds).to eq described_class::REAP_NAP
      expect(child_res).to be_a(Prog::Base::Exit)
      expect(ran.id).to eq child.id
      expect(child.reload.exitval).to eq("msg" => "popped")
      expect(later_child.reload.try).to eq 0
    end

    it "returns only main result if no child can be leased" do
      parent = described_class.create(prog: "Test", label: "reaper")
      described_class.create(parent_id: parent.id, prog: "Test", label: "napper", lease: Time.now + 10)

      nap = parent.run!
      expect(nap).to be_a(Prog::Base::Nap)
      expect(nap.seconds).to eq described_class::REAP_NAP
    end

    it "returns only main result if another process leases the child before it can be run" do
      parent = described_class.create(prog: "Test", label: "reaper")
      child = described_class.create(parent_id: parent.id, prog: "Test", label: "napper")
      expect(parent).to receive(:children_dataset).at_least(:once).and_wrap_original do |m|
        m.call.with_row_proc(proc do |values|
          described_class.call(values).tap { allow(it).to receive(:run).and_return(nil) }
        end)
      end

      nap = parent.run!
      expect(nap).to be_a(Prog::Base::Nap)
      expect(nap.seconds).to eq described_class::REAP_NAP
      expect(child.reload.try).to eq 0
    end
  end

  it "nap handler preserves signal schedule when concurrent incr detected" do
    st.update(label: "napper")

    st.take_lease_and_reload do
      # Simulate concurrent Signal between TAKE_LEASE_PS and nap handler.
      # The wake must fail the nap handler's compare-and-set; see
      # Strand::SCHEDULE_NO_LATER_THAN_NOW.
      Semaphore.incr(st.id, "test")

      ret = st.unsynchronized_run
      expect(ret).to be_a(Prog::Base::Nap)

      # Conditional UPDATE detected interference: schedule preserved at
      # signal's value (~NOW), NOT set to 123 seconds in the future.
      expect(st.schedule).to be < Time.now + 60
    end
  end

  it "does not adjust a zero second nap for unnotified deadlines" do
    st.update(label: "zero_napper", schedule: Time.now - 100, stack: [{"deadline_at" => Time.now + 1000}])
    st.take_lease_and_reload do
      expect(st.unsynchronized_run).to be_a(Prog::Base::Nap)
    end
    expect(st.reload.schedule).to be <= Time.now
  end

  it "raises if the strand is not valid when napping" do
    st.update(label: "napper")
    st.lease = nil
    expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Sequel::ValidationFailed) }
  end

  it "raises if the strand is not valid when hopping" do
    st.update(label: "hop_entry")
    st.lease = nil
    expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Sequel::ValidationFailed) }
    expect(st.reload.label).to eq "hop_entry"
  end

  it "raises if the strand is not valid when exiting" do
    st.update(label: "hop_exit", parent_id: st.id)
    st.lease = nil
    expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Sequel::ValidationFailed) }
    expect(st.reload.exitval).to be_nil
  end

  it "keeps the nap when the prog increments its own semaphore through the snap" do
    st.update(label: "snap_signal_napper", schedule: Time.now - 100)

    ret = st.unsynchronized_run
    expect(ret).to be_a(Prog::Base::Nap)

    expect(st.reload.schedule).to be > Time.now + 100
    expect(Semaphore.where(strand_id: st.id, name: "test_semaphore")).not_to be_empty
  end

  it "stays runnable when a semaphore arrives mid-run on an overdue strand" do
    st.update(label: "late_signal_napper", schedule: Time.now - 100)

    ret = st.unsynchronized_run
    expect(ret).to be_a(Prog::Base::Nap)

    expect(st.reload.schedule).to be <= Time.now
    expect(Semaphore.where(strand_id: st.id, name: "late_signal")).not_to be_empty
  end

  it "wakes up a strand scheduled in the future" do
    st.update(schedule: Time.now + 10000, stack: [{"waiting_strand_id" => st.id}])

    st.wakeup_waiting_strand

    expect(st.reload.schedule).to be_within(10).of(Time.now)
  end

  it "supports an array of strands" do
    st.update(schedule: Time.now + 10000, stack: [{"waiting_strand_id" => [st.id]}])

    st.wakeup_waiting_strand

    expect(st.reload.schedule).to be_within(10).of(Time.now)
  end

  it "keeps the schedule of an overdue strand on wakeup" do
    schedule = Time.now - 100
    st.update(schedule:, stack: [{"waiting_strand_id" => st.id}])

    st.wakeup_waiting_strand

    expect(st.reload.schedule).to be_within(1).of(schedule)
  end

  it "increments the given semaphore on the waiting strand, waking it up" do
    st.update(schedule: Time.now + 10000, stack: [{"waiting_strand_id" => st.id}])

    st.wakeup_waiting_strand(semaphore: "cert_renewed")

    expect(st.stack[0]).to eq({})
    expect(Semaphore.where(strand_id: st.id).select_map(:name)).to eq ["cert_renewed"]
    expect(st.reload.schedule).to be_within(10).of(Time.now)
  end

  it "does nothing when there is no strand waiting" do
    st.update(schedule: Time.now + 10000)

    expect { st.wakeup_waiting_strand }.not_to change { st.reload.schedule }
  end

  it "wakes up and consumes the strand stored under the given key" do
    st.update(schedule: Time.now + 10000, stack: [{"allocated_waiting_strand_id" => st.id, "waiting_strand_id" => st.id}])

    st.wakeup_waiting_strand("allocated_waiting_strand_id")

    expect(st.stack[0]).to eq({"waiting_strand_id" => st.id})
    expect(st.reload.schedule).to be_within(10).of(Time.now)
  end

  describe "strand run context" do
    it "exposes the running prog and label to the thread and restores the outer value" do
      Thread.current[:strand_run] = ["Outer", "label"]
      st = described_class.create(prog: "Test", label: "deferred_transaction_hopper")
      seen = nil
      allow(Clog).to receive(:emit).and_call_original
      expect(Clog).to receive(:emit).with("deferred_transaction_hopper outside transaction") { seen = Thread.current[:strand_run] }
      st.unsynchronized_run
      expect(seen).to eq ["Test", "deferred_transaction_hopper"]
      expect(Thread.current[:strand_run]).to eq ["Outer", "label"]
    ensure
      Thread.current[:strand_run] = nil
    end
  end

  describe "label duration metric" do
    def label_count(**labels)
      control_plane_metric(:strand_label_duration_seconds, **labels).fetch("+Inf")
    end

    it "records the target label of a hop within the same prog" do
      st = described_class.create(prog: "Test", label: "hop_entry")
      expect { st.unsynchronized_run }.to change { label_count(prog: "Test", label: "hop_entry", outcome: "hop", to: "hop_exit") }.by(1)
    end

    it "records the target prog and label of a push into another prog" do
      st = described_class.create(prog: "Test2", label: "pusher1")
      expect { st.unsynchronized_run }.to change { label_count(prog: "Test2", label: "pusher1", outcome: "hop", to: "Test.pusher2") }.by(1)
    end

    it "records an empty target on exit" do
      st = described_class.create(prog: "Test", label: "hop_exit")
      expect { st.unsynchronized_run }.to change { label_count(prog: "Test", label: "hop_exit", outcome: "exit", to: "") }.by(1)
    end
  end

  describe "timeline" do
    it "records label durations through push and pop and logs the timeline on exit" do
      st = described_class.create(prog: "Test", label: "hop_pusher")
      expect(Clog).to receive(:emit).with("strand timeline", instance_of(Hash)) do |_, data|
        timeline = data[:strand_timeline]
        expect(timeline[:strand]).to eq st.ubid
        expect(timeline[:prog]).to eq "Test"
        expect(timeline[:timeline].map(&:first)).to contain_exactly("hop_pusher", "pusher3", "hop_pushed")
        expect(timeline[:timeline].map { it[3] }).to eq timeline[:timeline].map { it[3] }.sort
        expect(timeline[:timeline].map { it[1] }).to eq [1, 1, 1]
        expect(timeline[:started_at]).to match(/\.\d{6} /)
        expect(timeline[:total]).to be_a Float
      end

      expect(st.unsynchronized_run).to be_a Prog::Base::Hop
      expect(st.stack.last["timeline"].keys).to eq ["hop_pusher"]
      expect(st.reload.stack.last["timeline"].keys).to eq ["hop_pusher"]
      expect(st.unsynchronized_run).to be_a Prog::Base::Hop
      expect(st.reload.unsynchronized_run).to be_a Prog::Base::Exit
      expect(st).not_to exist
    end

    it "totals the time since the timeline started rather than adding up labels that include pushed ones" do
      now = Time.now
      root_frame = {
        "last_label_changed_at" => st.send(:time_string, now - 10),
        "timeline_started_at" => st.send(:time_string, now - 100),
        "timeline" => {"hop_pusher" => [1, 90.0, 0.0], "pusher3" => [1, 80.0, 5.0]},
      }
      exiting = described_class.create(prog: "Test", label: "hop_exit", stack: [root_frame])
      expect(Clog).to receive(:emit).with("strand timeline", instance_of(Hash)) do |_, data|
        expect(data[:strand_timeline][:total]).to be_within(1).of(100)
      end
      expect(exiting.unsynchronized_run).to be_a Prog::Base::Exit
    end

    it "starts the timeline when the first label is left" do
      now = Time.at(1_800_000_000)
      allow(Time).to receive(:now).and_return(now)
      st = described_class.new(prog: "Vm::Metal::Nexus", label: "start", stack: [{}])
      timeline = st.send(:record_timeline, 2.0)
      expect(timeline).to eq("start" => [1, 2.0, 0.0])
      expect(Time.new(st.stack.last["timeline_started_at"])).to eq now - 2
    end

    it "counts and sums repeated labels of pushed progs under a prefix and keeps when they were first entered" do
      now = Time.at(1_800_000_000)
      allow(Time).to receive(:now).and_return(now)
      root_frame = {"timeline_started_at" => st.send(:time_string, now - 100), "timeline" => {"Test.pusher3" => [2, 3.0, 1.0]}}
      st = described_class.new(prog: "Test", label: "pusher3", stack: [{"link" => ["Github::GithubRunnerNexus", "wait"]}, root_frame])
      timeline = st.send(:record_timeline, 2.0)
      expect(timeline).to eq("Test.pusher3" => [3, 5.0, 1.0])
      expect(st.stack.last["timeline"]).to be timeline
    end

    it "only excludes existing progs" do
      described_class::TIMELINE_EXCLUDED_PROGS.each { expect(described_class.prog_verify(Object.const_get("Prog::#{it}"))).to eq it }
    end

    it "does not record a timeline for an excluded prog or a prog it pushed" do
      expect(described_class.new(prog: "Vnet::Metal::NicNexus", label: "wait", stack: [{}]).send(:record_timeline, 1)).to be_nil
      pushed = described_class.new(prog: "Vnet::RekeyNicTunnel", label: "setup_inbound", stack: [{"link" => ["Vnet::Metal::NicNexus", "wait"]}, {}])
      expect(pushed.send(:record_timeline, 1)).to be_nil
      expect(pushed.stack.last).to eq({})
    end

    if Config.unfrozen_test?
      it "does not log a timeline when an excluded prog exits" do
        stub_const("Strand::TIMELINE_EXCLUDED_PROGS", ["Test"])
        exiting = described_class.create(prog: "Test", label: "hop_exit")
        expect(Clog).not_to receive(:emit).with("strand timeline", anything)
        expect(exiting.unsynchronized_run).to be_a Prog::Base::Exit
        expect(exiting).not_to exist
      end
    end

    it "does not record a timeline without a stack frame" do
      st = described_class.new(prog: "Vm::Metal::Nexus", label: "wait", stack: [])
      expect(st.send(:record_timeline, 1)).to be_nil
    end
  end

  it "logs end of strand if it took long" do
    now = Time.now
    st.label = "napper"
    st.save_changes
    expect(Time).to receive(:now).and_return(now - 11)
    expect(Time).to receive(:now).and_return(now).at_least(:once)
    expect(Clog).to receive(:emit).with("finished strand", instance_of(Hash)).and_call_original
    expect { st.unsynchronized_run }.to change { control_plane_metric(:strand_run_duration_seconds, prog: "Test", label: "napper").fetch("sum") }.by(a_value_within(0.001).of(11))
  end
end

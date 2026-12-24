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

    # Uses a DB logger to count queries, which is not possible when DB is frozen
    context "when releasing the lease", if: Config.unfrozen_test? do
      def release_lease_query_count
        io = StringIO.new
        logger = Logger.new(io)
        DB.loggers << logger
        yield
        io.string.scan(/lease = now\(\) - '1000 years'::interval WHERE id = \S+ AND lease = \S+ RETURNING id\b/).size
      ensure
        DB.loggers.delete(logger)
      end

      it "releases the lease in the same query that saves the final nap" do
        st.label = "napper"
        st.save_changes
        expect(release_lease_query_count { expect(st.run).to be_a(Prog::Base::Nap) }).to eq 0
        expect(st.lease).to be < Time.utc(1100)
        expect(st.this.get(:lease)).to eq st.lease
      end

      it "keeps the lease between runs, releasing it when saving the final exit" do
        parent = described_class.create(prog: "Test", label: "reaper")
        st = described_class.create(parent_id: parent.id, prog: "Test", label: "hop_entry")
        leases = []
        expect(st).to receive(:unsynchronized_run).twice.and_wrap_original do |m|
          leases << st.this.get(:lease)
          m.call
        end
        expect(release_lease_query_count { expect(st.run(10)).to be_a(Prog::Base::Exit) }).to eq 0
        expect(leases.uniq.length).to eq 1
        expect(leases.first).to be > Time.now
        expect(st.this.get(:lease)).to be < Time.utc(1100)
        expect(st.exitval).to eq({msg: "hop finished"})
      end

      it "releases the lease in a separate query if the deadline passes when another run is allowed" do
        st.label = "hop_entry"
        st.save_changes
        expect(release_lease_query_count { expect(st.run).to be_a(Prog::Base::Hop) }).to eq 1
        expect(st.this.get(:lease)).to be < Time.utc(1100)
      end

      it "does not save and reports a lease violation if the lease changed before the final save" do
        st.label = "napper"
        st.save_changes
        expect(st).to receive(:unsynchronized_run).and_wrap_original do |m|
          st.this.update(lease: Sequel[:lease] + Sequel.cast("1 second", :interval))
          m.call
        end
        expect(Clog).not_to receive(:emit).with("exception terminates strand run", anything)
        expect(Clog).to receive(:emit).with("lease violated data", instance_of(Hash)).and_call_original
        allow(Clog).to receive(:emit).and_call_original
        expect(release_lease_query_count { expect { st.run }.to raise_error RuntimeError, "BUG: lease violated" }).to eq 0
        expect(st.this.get([:label, :try])).to eq ["napper", 1]
        expect(st.this.get(:lease)).to be > Time.now
      end

      it "releases the lease in a separate query if the final save raises" do
        st.label = "napper"
        st.save_changes
        expect(st).to receive(:save_changes).and_raise("save failed")
        expect(release_lease_query_count { expect { st.run }.to raise_error described_class::RunError }).to eq 1
        expect(st.values[:lease]).to be_a(Time)
        expect(st.values[:lease]).to be > Time.now
        expect(st.this.get(:lease)).to be < Time.utc(1100)
      end

      it "releases the lease in a separate query if unwound without an exception before the final save" do
        st.label = "napper"
        st.save_changes
        expect(st).to receive(:save_changes) { throw :unwind }
        expect(release_lease_query_count { catch(:unwind) { st.run } }).to eq 1
        expect(st.this.get(:lease)).to be < Time.utc(1100)
      end

      it "assumes the lease was released if the thread is aborting during the final save" do
        st.label = "napper"
        st.save_changes
        expect(st).to receive(:save_changes) { throw :unwind }
        allow(Thread.current).to receive(:status).and_return("aborting")
        expect(release_lease_query_count { catch(:unwind) { st.run } }).to eq 0
        # The final save did not run, so the lease is left to expire
        expect(st.this.get(:lease)).to be > Time.now
      end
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

  it "logs end of strand if it took long" do
    now = Time.now
    st.label = "napper"
    st.save_changes
    expect(Time).to receive(:now).and_return(now - 10)
    expect(Time).to receive(:now).and_return(now).at_least(:once)
    expect(Clog).to receive(:emit).with("finished strand", instance_of(Hash)).and_call_original
    expect { st.unsynchronized_run }.to change { control_plane_metric(:strand_run_duration_seconds, prog: "Test", label: "napper").fetch("sum") }.by(a_value_within(0.001).of(10))
  end
end

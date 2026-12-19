# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::Base do
  it "does not allow failure of one child strand run via Strand#run! to affect other strands" do
    parent = Strand.create(prog: "Test", label: "reap_emit_reaped_children")
    popper = Strand.create(parent_id: parent.id, prog: "Test", label: "popper")
    failer = Strand.create(parent_id: parent.id, prog: "Test", label: "failer", schedule: Time.now + 5)
    Strand.create(parent_id: parent.id, prog: "Test", label: "napper", lease: Time.now + 10)

    messages = []
    expect(Clog).to receive(:emit).twice.and_wrap_original do |method, message, metadata = {}|
      messages << [message, metadata.dig(:strand_exited, :strand)]
      method.call(message, metadata)
    end

    nap, child_res, child = parent.run!
    expect(nap).to be_a Prog::Base::Nap
    expect(child_res).to be_a Prog::Base::Exit
    expect(child.id).to eq popper.id

    expect(Sshable).to receive(:repl?).and_return(true).at_least(:once)
    expect { parent.run! }.to raise_error(RuntimeError, "failure")
    expect(messages).to eq [["exited", popper.ubid], ["child exit", ["popped", popper.ubid]]]
    expect(popper).not_to exist
    expect(failer.this.get(:exitval)).to be_nil
  end

  it "reap works if child strand has child strand that needs to be reaped" do
    parent = Strand.create(prog: "Test", label: "reap_exit_no_children")
    child = Strand.create(parent_id: parent.id, prog: "Test", label: "popper", exitval: {"msg" => "child exit"})
    grandchild = Strand.create(parent_id: child.id, prog: "Test", label: "failer", exitval: {"msg" => "grandchild exit"})
    parent.run
    expect(parent.exists?).to be false
    expect(child.exists?).to be false
    expect(grandchild.exists?).to be false
  end

  it "parent reap naps for Strand::REAP_NAP seconds without running children if children are active and nap is not given" do
    parent = Strand.create(prog: "Test", label: "bud_napper")
    hop = parent.unsynchronized_run
    expect(hop).to be_a Prog::Base::Hop
    expect(hop.new_label).to eq "reaper"

    nap = parent.unsynchronized_run
    expect(nap).to be_a Prog::Base::Nap
    expect(nap.seconds).to eq Strand::REAP_NAP
    expect(parent.children.first.try).to eq 0
  end

  it "can bud and reap" do
    parent = Strand.create(prog: "Test", label: "budder")
    expect {
      parent.unsynchronized_run
    }.to change { parent.children_dataset.empty? }.from(true).to(false)

    child_id = parent.children.first.id
    Semaphore.incr(child_id, :should_get_deleted)

    expect {
      # Running the child via run! sets the exitval.
      _, child_res, child = parent.run!
      expect(child_res).to be_a Prog::Base::Exit
      expect(child.id).to eq child_id

      # Parent notices exitval is set and reaps the child.
      parent.run
    }.to change { parent.children_dataset.empty? }.from(false).to(true).and change {
      Semaphore.where(strand_id: child_id).empty?
    }.from(false).to(true).and change {
      parent.children.empty?
    }.from(false).to(true).and change {
      Strand[child_id].nil?
    }.from(false).to(true)
  end

  it "naps while active children remain when fallthrough: :when_idle" do
    parent = Strand.create(prog: "Test", label: "reap_when_idle")
    Strand.create(parent_id: parent.id, prog: "Test", label: "napper")
    nap = parent.unsynchronized_run
    expect(nap).to be_a Prog::Base::Nap
    expect(nap.seconds).to eq 5
  end

  it "falls through to the caller once no active children remain when fallthrough: :when_idle" do
    parent = Strand.create(prog: "Test", label: "reap_when_idle")
    child = Strand.create(parent_id: parent.id, prog: "Test", label: "napper", exitval: {"msg" => "done"})
    expect(parent.unsynchronized_run).to be_a Prog::Base::Exit
    expect(child).not_to exist
  end

  it "failures when running child strand via Strand#run! affect try in child but not in parent" do
    parent = Strand.create(prog: "Test", label: "reaper")
    child = Strand.create(parent_id: parent.id, prog: "Test", label: "failer")
    expect { parent.run! }.to raise_error(Strand::RunError)
    expect(child.reload.try).to eq 1
    expect(parent.reload.try).to eq 0
  end

  it "keeps children array state in sync even in consecutive-run mode" do
    parent = Strand.create(prog: "Test", label: "reap_exit_no_children")
    child = Strand.create(parent_id: parent.id, prog: "Test", label: "napper")

    expect(parent.run(10)).to be_a Prog::Base::Nap
    expect(parent.associations).to be_empty

    child.destroy
    expect(parent.run(10)).to be_a Prog::Base::Exit
    expect(parent.associations).to be_empty
  end

  describe "#pop" do
    it "can reject unanticipated values" do
      expect {
        Strand.new(prog: "Test", label: "bad_pop").unsynchronized_run
      }.to raise_error RuntimeError, "BUG: must pop with string or hash"
    end

    it "crashes is the stack is malformed" do
      expect {
        Strand.new(prog: "Test", label: "popper", stack: [{}] * 2).unsynchronized_run
      }.to raise_error RuntimeError, "BUG: expect no stacks exceeding depth 1 with no back-link"
    end
  end

  it "can push prog and frames on the stack" do
    st = Strand.create(prog: "Test", label: "pusher1")
    expect {
      st.run
    }.to change { st.label }.from("pusher1").to("pusher2")
    expect(st.retval).to be_nil

    expect {
      st.run
    }.to change { st.label }.from("pusher2").to "pusher3"
    expect(st.retval).to be_nil

    expect {
      st.run
    }.to change { st.label }.from("pusher3").to "pusher2"
    expect(st.retval).to eq({"msg" => "3"})

    expect {
      st.run
    }.to change { st.label }.from("pusher2").to "pusher1"
    expect(st.retval).to eq({"msg" => "2"})

    st.run
    expect(st.exitval).to eq({"msg" => "1"})

    expect { st.run }.to raise_error "already deleted"
    expect { st.reload }.to raise_error Sequel::NoExistingObject
  end

  it "can push prog and frames on the stack and return to a different label using hop_push" do
    st = Strand.create(prog: "Test", label: "hop_pusher")
    expect {
      st.run
    }.to change { st.label }.from("hop_pusher").to("pusher3")
    expect(st.retval).to be_nil
    expect(st.stack.length).to eq 2
    expect(st.reload.stack.first).to eq("subject_id" => st.id, "link" => ["Test", "hop_pushed"], "test_level" => "2")

    expect {
      st.run
    }.to change { st.label }.from("pusher3").to("hop_pushed")
    expect(st.retval).to eq({"msg" => "2"})
    expect(st.stack.length).to eq 1

    st.run
    expect(st.exitval).to eq({"msg" => "hop_push returned 2"})
  end

  it "uses start label and empty frame by default for hop_push" do
    st = Strand.create(prog: "Test", label: "hop_push_defaults")
    expect {
      st.run
    }.to change { st.label }.from("hop_push_defaults").to("start")
    expect(st.stack.first).to eq("subject_id" => st.id, "link" => ["Test", "hop_pushed"])
  end

  it "can nap" do
    st = Strand.create(prog: "Test", label: "napper")
    ante = st.schedule
    st.run
    post = st.schedule
    expect(post - ante).to be > 121
  end

  it "can hop with a nap" do
    st = Strand.create(prog: "Test", label: "nap_hopper")
    st.run(10)
    expect(st.label).to eq "hop_exit"
    expect(st.exitval).to be_nil
    expect(st.this.get(:schedule)).to be_within(5).of(Time.now + 123)
  end

  it "can push new subject_id" do
    st = Strand.create(prog: "Test", label: "push_subject_id")
    st.run
    expect(st.stack.first["subject_id"]).not_to eq(st.id)
  end

  it "requires a symbol for hop" do
    expect {
      Strand.new(prog: "Test", label: "invalid_hop").unsynchronized_run
    }.to raise_error RuntimeError, "BUG: #hop only accepts a symbol"
  end

  it "requires valid label for hop" do
    expect {
      Strand.new(prog: "Test", label: :invalid_hop_target).unsynchronized_run
    }.to raise_error RuntimeError, "BUG: not valid hop target"
  end

  it "can manipulate semaphores" do
    st = Strand.create(prog: "Test", label: "increment_semaphore")
    expect {
      st.run
    }.to change { Semaphore.where(strand_id: st.id).any? }.from(false).to(true)

    st.label = "decrement_semaphore"
    expect {
      st.unsynchronized_run
    }.to change { Semaphore.where(strand_id: st.id).any? }.from(true).to(false)
  end

  describe "deferred transaction start" do
    let(:events) { [] }

    before do
      allow(described_class).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        events << :transaction_start
        m.call(**kwargs, &block)
      end
      allow(Clog).to receive(:emit).and_wrap_original do |m, message, *args|
        events << message
        m.call(message, *args)
      end
    end

    it "uses a transaction around the entire run by default" do
      st = Strand.create(prog: "Test", label: "napper")
      expect(st.unsynchronized_run).to be_a Prog::Base::Nap
      expect(events).to eq [:transaction_start]
    end

    it "runs label outside of transaction if the prog does not want a transaction around the run" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_napper")
      nap = st.unsynchronized_run
      expect(nap).to be_a Prog::Base::Nap
      expect(nap.seconds).to eq 123
      expect(events).to eq ["deferred_transaction_napper outside transaction"]
      expect(st.reload.schedule).to be > Time.now + 120
    end

    it "does not use a transaction when hopping outside of start_transaction" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_direct_hopper")
      hop = st.unsynchronized_run
      expect(hop).to be_a Prog::Base::Hop
      expect(hop.new_label).to eq "hop_exit"
      expect(events).to eq ["deferred_transaction_direct_hopper outside transaction", "hopped"]
      expect(st.reload.label).to eq "hop_exit"
    end

    it "does not use a transaction when exiting a strand with a parent" do
      parent = Strand.create(prog: "Test", label: "reaper")
      st = Strand.create(prog: "Test", label: "deferred_transaction_popper", parent_id: parent.id)
      expect(st.unsynchronized_run).to be_a Prog::Base::Exit
      expect(events).to eq ["deferred_transaction_popper outside transaction", "exited"]
      expect(st.reload.exitval).to eq("msg" => "popped")
    end

    describe "when run via Strand#run!" do
      let(:parent) { Strand.create(prog: "Test", label: "reaper") }

      def run_child(label)
        child = Strand.create(prog: "Test", label:, parent_id: parent.id)
        _, _, ran = parent.run!
        expect(ran.id).to eq child.id
        child
      end

      it "runs child outside of parent transaction for a prog that does not use a transaction when napping" do
        child = run_child("deferred_transaction_napper")
        expect(events).to eq [:transaction_start, "deferred_transaction_napper outside transaction"]
        expect(child.reload.schedule).to be > Time.now + 120
      end

      it "runs child outside of parent transaction for a prog that defers transaction start" do
        child = run_child("deferred_transaction_hopper")
        expect(events).to eq [
          :transaction_start,
          "deferred_transaction_hopper outside transaction",
          :transaction_start,
          "deferred_transaction_hopper inside transaction",
          "hopped",
        ]
        expect(child.reload.label).to eq "hop_exit"
      end

      it "runs child in its own transaction for a prog that uses a transaction around the run" do
        child = run_child("napper")
        expect(events).to eq [:transaction_start, :transaction_start]
        expect(child.reload.schedule).to be > Time.now + 120
      end
    end

    it "uses a transaction when exiting a strand without a parent" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_popper")
      expect(st.unsynchronized_run).to be_a Prog::Base::Exit
      expect(events).to eq ["deferred_transaction_popper outside transaction", :transaction_start, "exited"]
    end

    it "runs start_transaction block inside transaction" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_hopper")
      hop = st.unsynchronized_run
      expect(hop).to be_a Prog::Base::Hop
      expect(hop.new_label).to eq "hop_exit"
      expect(events).to eq [
        "deferred_transaction_hopper outside transaction",
        :transaction_start,
        "deferred_transaction_hopper inside transaction",
        "hopped",
      ]
      expect(st.reload.label).to eq "hop_exit"
    end

    it "runs start_transaction block inside the transaction around the run" do
      st = Strand.create(prog: "Test", label: "start_transaction_hopper")
      hop = st.unsynchronized_run
      expect(hop).to be_a Prog::Base::Hop
      expect(hop.new_label).to eq "hop_exit"
      expect(events).to eq [:transaction_start, "hopped"]
      expect(st.reload.label).to eq "hop_exit"
    end

    it "yields directly in start_transaction_if_needed inside a start_transaction block" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_nested_hopper")
      hop = st.unsynchronized_run
      expect(hop).to be_a Prog::Base::Hop
      expect(hop.new_label).to eq "hop_exit"
      expect(events).to eq [
        "deferred_transaction_nested_hopper outside transaction",
        :transaction_start,
        "deferred_transaction_nested_hopper inside transaction",
        "hopped",
      ]
      expect(st.reload.label).to eq "hop_exit"
    end

    it "yields directly in start_transaction_if_needed inside the transaction around the run" do
      st = Strand.create(prog: "Test", label: "start_transaction_if_needed_hopper")
      expect(st.unsynchronized_run).to be_a Prog::Base::Hop
      expect(events).to eq [:transaction_start, "start_transaction_if_needed_hopper inside transaction", "hopped"]
      expect(st.reload.label).to eq "hop_exit"
    end

    it "raises if start_transaction block does not provide flow control" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_no_flow_control")
      expect { st.unsynchronized_run }.to raise_error(Strand::InternalError, "BUG: Prog Test#deferred_transaction_no_flow_control did not provide flow control")
    end

    it "raises if start_transaction block does not provide flow control inside the transaction around the run" do
      st = Strand.create(prog: "Test", label: "start_transaction_no_flow_control")
      expect { st.unsynchronized_run }.to raise_error(Strand::InternalError, "BUG: Prog Test#start_transaction_no_flow_control did not provide flow control")
    end

    it "does not run label if before_run provides flow control" do
      st = Strand.create(prog: "Test", label: "deferred_transaction_hopper")
      Semaphore.incr(st.id, :destroy)
      hop = st.unsynchronized_run
      expect(hop).to be_a Prog::Base::Hop
      expect(hop.new_label).to eq "destroy"
      expect(events).to eq [:transaction_start, "hopped"]
    end

    it "runs before_destroy inside the transaction" do
      st = Strand.create(prog: "Test2", label: "deferred_transaction_napper")
      expect(st.unsynchronized_run).to be_a Prog::Base::Nap
      events.clear

      Semaphore.incr(st.id, :destroy)
      expect(st.unsynchronized_run).to be_a Prog::Base::Exit
      expect(events).to eq [:transaction_start, "before destroy called", "exited"]
    end

    if defined?(Prog::Base::InvalidTransactionUse)
      it "raises if a transaction is used before start_transaction" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_invalid_transaction")
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "Transactions not allowed between label start and start_transaction call in this prog label (Prog::Test#deferred_transaction_invalid_transaction)") }
        expect(DB.disallow_transactions?).to be false
      end

      it "raises if a label is called directly from another label before start_transaction" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_nested_label")
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "transactions already disallowed (possible nested call to label deferred_transaction_napper)") }
        expect(DB.disallow_transactions?).to be false
      end

      it "raises if the sem_snap is not empty when skipping transaction for prog" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_decrement_semaphore")
        Semaphore.incr(st.id, :test_semaphore)
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "sem_snap has semaphore decrements to apply, start a transaction before decrementing semaphores") }
      end

      it "raises if an INSERT is used before start_transaction" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_invalid_insert")
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "INSERT is not allowed between label start and start_transaction call in this prog label (Prog::Test#deferred_transaction_invalid_insert)") }
        expect(DB.disallow_transactions?).to be false
        expect(Semaphore.where(strand_id: st.id).count).to eq 0
      end

      it "raises if an UPDATE is used before start_transaction" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_invalid_update")
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "UPDATE is not allowed between label start and start_transaction call in this prog label (Prog::Test#deferred_transaction_invalid_update)") }
        expect(DB.disallow_transactions?).to be false
      end

      it "raises if a DELETE is used before start_transaction" do
        st = Strand.create(prog: "Test", label: "deferred_transaction_invalid_delete")
        Semaphore.incr(st.id, :test_semaphore)
        expect { st.unsynchronized_run }.to raise_error(Strand::RunError) { expect(it.cause).to be_a(Prog::Base::InvalidTransactionUse).and have_attributes(message: "DELETE is not allowed between label start and start_transaction call in this prog label (Prog::Test#deferred_transaction_invalid_delete)") }
        expect(DB.disallow_transactions?).to be false
        expect(Semaphore.where(strand_id: st.id).count).to eq 1
      end
    end
  end

  describe Prog::Base, :current_prog do
    it "returns nil if Progs are not in the call stack" do
      expect(described_class.current_prog).to be_nil
    end

    it "can have its label located deeper in the call stack by Prog.current_prog" do
      st = Strand.create(prog: "Test", label: "callee_find_current_prog")
      expect(described_class).to receive(:current_prog).and_wrap_original do |om, *args, **kwargs, &blk|
        om.call(*args, **kwargs, &blk).tap { expect(it).to eq("Prog::Test#callee_find_current_prog") }
      end
      st.run
    end
  end

  it "calls before_run if it is available" do
    st = Strand.create(prog: "Vm::Aws::Nexus", label: "wait")
    prg = Prog::Vm::Aws::Nexus.new(st, false)
    expect(st).to receive(:prog_class).and_return(class_double(prg.class, new: prg))
    expect(prg).to receive(:before_run)
    expect(prg).to receive(:wait).and_throw(:prog_return, Prog::Base::Nap.new(30))
    st.unsynchronized_run
  end

  describe "#delete_from_stack" do
    it "deletes specified keys from the stack" do
      st = Strand.create(prog: "Test", label: "napper",
        stack: [{"key1" => "value1", "key2" => "value2", "key3" => "value3"}])

      prg = described_class.new(st)
      prg.delete_from_stack("key1", "key3")

      expect(prg.strand.stack[0]).to eq({"key2" => "value2"})
    end
  end

  context "when rendering FlowControl strings" do
    it "can render hop" do
      expect(
        described_class::Hop.new("OldProg", "old_label", nil,
          Strand.new(prog: "NewProg", label: "new_label")).to_s,
      ).to eq("hop OldProg#old_label -> NewProg#new_label")

      expect(
        described_class::Hop.new("OldProg", "old_label", 10,
          Strand.new(prog: "NewProg", label: "new_label")).to_s,
      ).to eq("hop OldProg#old_label -> NewProg#new_label (nap 10)")
    end

    it "can render nap" do
      expect(described_class::Nap.new("10").to_s).to eq("nap for 10 seconds")
    end

    it "can render exit" do
      expect(described_class::Exit.new(
        Strand.new(prog: "TestProg", label: "exiting_label"), {"msg" => "done"},
      ).to_s).to eq('Strand exits from TestProg#exiting_label with {"msg" => "done"}')
    end
  end

  context "with deadlines" do
    it "registers a deadline only if the current deadline is nil, later or to a different target" do
      st = Strand.create(prog: "Test", label: :set_expired_deadline)

      # register if current deadline is nil
      expect {
        st.unsynchronized_run
      }.to change { st.stack.first["deadline_at"] }

      # register if current deadline is further in the time
      st.label = :set_expired_deadline
      st.stack.first["deadline_at"] = st.time_string(Time.now + 30)
      expect {
        st.unsynchronized_run
      }.to change { st.stack.first["deadline_at"] }

      # register if the target is different
      st.label = :set_expired_deadline
      st.stack.first["deadline_target"] = "napper"
      expect {
        st.unsynchronized_run
      }.to change { st.stack.first["deadline_at"] }
      st.unsynchronized_run

      # ignore if new deadline is further in the time and target is same
      st.label = :set_expired_deadline
      st.stack.first["deadline_at"] = st.time_string(Time.now - 60)
      st.stack.first["deadline_target"] = "pusher2"
      expect {
        st.unsynchronized_run
      }.not_to change { st.stack.first["deadline_at"] }

      # allow to explicitly extend deadline
      st.label = :extend_deadline
      st.stack.first["deadline_at"] = st.time_string(Time.now)
      st.stack.first["deadline_target"] = "pusher2"
      expect {
        st.unsynchronized_run
      }.to change { st.stack.first["deadline_at"] }
    end

    it "limits deadline_at when allow_extension is an integer" do
      st = Strand.create(prog: "Test", label: :extend_deadline_with_limit)
      st.unsynchronized_run

      deadline_start = Time.new(st.stack.first["deadline_start"])
      deadline_at = Time.new(st.stack.first["deadline_at"])
      expect(deadline_start).to be_within(1).of(Time.now)
      expect(deadline_at).to be_within(1).of(deadline_start + 10 * 60)

      # move back start to test limit
      st.label = :extend_deadline_with_limit
      deadline_start -= 25 * 60
      st.stack.first["deadline_start"] = st.time_string(deadline_start)
      st.unsynchronized_run

      new_deadline_start = Time.new(st.stack.first["deadline_start"])
      new_deadline_at = Time.new(st.stack.first["deadline_at"])
      expect(new_deadline_start).to eq(deadline_start)
      expect(new_deadline_at).to be_within(1).of(deadline_start + 30 * 60)
    end

    it "triggers a page exactly once when deadline is expired" do
      st = Strand.create(prog: "Test", label: :set_expired_deadline)
      st.unsynchronized_run
      expect {
        st.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(1)
      expect(Page.active.first.resource_id).to eq st.id
      expect(st.stack.last["deadline_notified"]).to be true

      expect(Prog::PageNexus).not_to receive(:assemble)
      expect {
        st.unsynchronized_run
      }.not_to change { Page.active.count }.from(1)
    end

    it "records whether the deadline should page in the frame" do
      st = Strand.create(prog: "Test", label: :set_expired_no_page_deadline)
      st.unsynchronized_run
      expect(st.stack.first["deadline_page"]).to be false
    end

    it "pages with the given severity when the deadline expires" do
      st = Strand.create(prog: "Test", label: :set_expired_warning_deadline)
      st.unsynchronized_run
      expect(st.stack.first["deadline_page"]).to eq "warning"

      expect {
        st.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(1)
      expect(Page.active.first.severity).to eq "warning"
    end

    it "raises for an invalid page severity" do
      nx = Prog::Test.new(Strand.create(prog: "Test", label: :start))
      expect { nx.register_deadline("pusher2", 1, page: "bogus", message: "reach pusher2") }.to raise_error(Strand::InternalError, 'BUG: invalid deadline page severity: "bogus"')
    end

    it "logs the expired deadline instead of paging when the deadline opts out" do
      st = Strand.create(prog: "Test", label: :set_expired_no_page_deadline)
      st.unsynchronized_run

      allow(Clog).to receive(:emit)
      expect(Prog::PageNexus).not_to receive(:assemble)
      expect {
        st.unsynchronized_run
      }.not_to change { Page.active.count }.from(0)

      expect(Clog).to have_received(:emit).with(
        "#{st.ubid} did not reach pusher2 within deadline! Test.pusher1 did not reach pusher2 on time",
        {expired_deadline: {strand: st.ubid, prog: "Test", label: "pusher1", deadline_target: "pusher2"}},
      )
      expect(st.stack.last["deadline_notified"]).to be true
    end

    it "emits the log only once across repeated runs" do
      st = Strand.create(prog: "Test", label: :set_expired_no_page_deadline)

      allow(Clog).to receive(:emit)
      3.times { st.unsynchronized_run }

      expect(Clog).to have_received(:emit).with(
        "#{st.ubid} did not reach pusher2 within deadline! Test.pusher1 did not reach pusher2 on time",
        {expired_deadline: {strand: st.ubid, prog: "Test", label: "pusher1", deadline_target: "pusher2"}},
      ).once
    end

    it "automatically shortens nap if there is an unnotified deadline before it" do
      t = Time.now + 10
      st = Strand.create(prog: "Test", label: :napper, stack: [{"deadline_at" => t.to_s, "deadline_target" => "foo"}])
      st.unsynchronized_run
      expect(st.this.get(:schedule)).to be_within(5).of(t)
    end

    it "uses near the current time for an unnotified deadline in the past" do
      st = Strand.create(prog: "Test", label: "nap_with_expired_deadline")
      st.unsynchronized_run
      expect(st.this.get(:schedule)).to be_within(5).of(Time.now)
    end

    it "does not automatically shorten nap if there is a notified deadline before it" do
      t = Time.now + 10
      st = Strand.create(prog: "Test", label: :napper, stack: [{"deadline_at" => t.to_s, "deadline_target" => "foo", "deadline_notified" => true}])
      st.unsynchronized_run
      expect(st.this.get(:schedule)).to be_within(5).of(Time.now + 123)
    end

    it "resolves the page if the frame is popped" do
      st = Strand.create(prog: "Test", label: :set_popping_deadline1)
      st.unsynchronized_run
      st.unsynchronized_run
      expect {
        st.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(1)

      expect {
        st.unsynchronized_run

        page_id = Page.first.id
        Strand[page_id].unsynchronized_run
        Strand[page_id].unsynchronized_run
      }.to change { Page.active.count }.from(1).to(0)
    end

    it "resolves the page of the budded prog when pop" do
      st = Strand.create(prog: "Test", label: :set_popping_deadline_via_bud)
      st.unsynchronized_run
      child = st.children.first
      child.unsynchronized_run
      expect {
        child.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(1)

      expect {
        child.unsynchronized_run

        page_id = Page.first.id
        Strand[page_id].unsynchronized_run
        Strand[page_id].unsynchronized_run
      }.to change { Page.active.count }.from(1).to(0)
    end

    it "resolves the page once the target is reached" do
      st = Strand.create(prog: "Test", label: :napper)
      page_id = Prog::PageNexus.assemble("dummy-summary", ["Deadline", st.id, st.prog, :napper], st.ubid, resource_id: st.id).id

      st.stack.first["deadline_target"] = "napper"
      st.stack.first["deadline_at"] = Time.now - 1

      expect {
        st.unsynchronized_run
        Strand[page_id].unsynchronized_run
        Strand[page_id].unsynchronized_run
      }.to change { Page.active.count }.from(1).to(0)
    end

    it "resolves the page once a new deadline is registered" do
      st = Strand.create(prog: "Test", label: :start)
      page_id = Prog::PageNexus.assemble("dummy-summary", ["Deadline", st.id, st.prog, :napper], st.ubid, resource_id: st.id).id

      st.stack.first["deadline_target"] = "napper"
      st.stack.first["deadline_at"] = st.time_string(Time.now - 1)

      st.update(label: :set_popping_deadline2)

      expect {
        st.unsynchronized_run

        page_id = Page.first.id
        Strand[page_id].unsynchronized_run
        Strand[page_id].unsynchronized_run
      }.to change { Page.active.count }.from(1).to(0)
    end

    it "deletes the deadline information once the target is reached" do
      st = Strand.create(prog: "Test", label: :napper)
      st.stack.first["deadline_target"] = "napper"
      st.stack.first["deadline_at"] = st.time_string(Time.now - 1)

      expect(st.stack.first).to receive(:delete).with("deadline_target")
      expect(st.stack.first).to receive(:delete).with("deadline_at")
      expect(st.stack.first).to receive(:delete).with("deadline_start")
      expect(st.stack.first).to receive(:delete).with("deadline_page")
      expect(st.stack.first).to receive(:delete).with("deadline_notified")
      expect(st.stack.first).to receive(:delete).with("deadline_message")

      st.unsynchronized_run
    end

    it "can create pages for progs that are not on the top of the stack" do
      st = Strand.create(prog: "Test2", label: "pusher1")
      st.stack.first["deadline_target"] = "t1"
      st.stack.first["deadline_at"] = st.time_string(Time.now + 1)
      st.unsynchronized_run
      st.stack[1]["deadline_at"] = st.time_string(Time.now - 1)
      st.stack.first["deadline_target"] = "t2"
      st.stack.first["deadline_at"] = st.time_string(Time.now - 1)

      expect {
        st.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(2)

      expect(Page.all.map(&:summary)).to include(
        "#{st.ubid} has an expired deadline! Test2.pusher2 did not reach t1 on time",
        "#{st.ubid} has an expired deadline! Test.pusher2 did not reach t2 on time",
      )
    end

    it "can create a page with extra data from a vm" do
      vm = create_vm
      st = Strand.create_with_id(vm, prog: "Test", label: :napper, stack: [{"deadline_at" => Time.now - 1, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["location"]).to eq(vm.location.display_name)
      expect(page.details["vcpus"]).to eq(vm.vcpus)
    end

    it "can create a page with extra data from a vm with a vm host" do
      vm = create_vm(vm_host: create_vm_host(data_center: "FSN1-DC1"))
      st = Strand.create_with_id(vm, prog: "Test", label: :napper, stack: [{"deadline_at" => Time.now - 1, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["vm_host"]).to eq(vm.vm_host.ubid)
      expect(page.details["data_center"]).to eq(vm.vm_host.data_center)
    end

    it "can create a page with extra data from a vm host" do
      vmh = create_vm_host(data_center: "FSN1-DC1")
      create_vm(vm_host: vmh)
      st = Strand.create_with_id(vmh, prog: "Test", label: :napper, stack: [{"deadline_at" => Time.now - 1, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["arch"]).to eq(vmh.arch)
      expect(page.details["vm_count"]).to eq(1)
    end

    it "can create a page with extra data from a vm host slice" do
      slice = VmHostSlice.create(vm_host_id: create_vm_host.id, name: "standard", family: "standard", cores: 1, total_cpu_percent: 200, used_cpu_percent: 200, total_memory_gib: 8, used_memory_gib: 8)
      st = Strand.create_with_id(slice, prog: "Test", label: :napper, stack: [{"deadline_at" => Time.now - 1, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["vm_host"]).to eq(slice.vm_host.ubid)
      expect(page.details["location"]).to eq(slice.vm_host.location.display_name)
    end

    it "can create a page with extra data from a github runner" do
      installation = GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project: Project.create(name: "test-project"))
      runner = GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", installation:)
      st = Strand.create_with_id(runner, prog: "Test", label: :napper, stack: [{"deadline_at" => Time.now - 1, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["label"]).to eq("ubicloud-standard-2")
      expect(page.details["installation"]).to eq(installation.ubid)
    end

    it "can create a page with extra data from a github runner with a vm" do
      vm = create_vm(vm_host: create_vm_host(data_center: "FSN1-DC1"))
      installation = GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project: Project.create(name: "test-project"))
      runner = GithubRunner.create(label: "ubicloud-standard-2", repository_name: "my-repo", vm_id: vm.id, location_id: vm.location_id, installation:)
      st = Strand.create_with_id(runner, prog: "Test", label: :napper, stack: [{"deadline_at" => (Time.now - 1).to_s, "deadline_target" => "start"}])
      st.unsynchronized_run
      page = Page.active.first
      expect(page).not_to be_nil
      expect(page.details["vm"]).to eq(vm.ubid)
      expect(page.details["data_center"]).to eq(vm.vm_host.data_center)
    end

    it "can create a page with extra data from a postgres server" do
      project = Project.create(name: "test-project")
      resource = create_postgres_resource(project:, location_id: Location[name: "hetzner-fsn1"].id)
      server = create_postgres_server(resource:)
      server.strand.update(prog: "Test", label: :napper, stack: [{"deadline_at" => server.strand.time_string(Time.now - 1), "deadline_target" => "start"}])
      server.strand.unsynchronized_run
      page = Page.first
      expect(page).not_to be_nil
      expect(page.details["resource_name"]).to eq(resource.name)
      expect(page.details["role"]).to eq("primary")
      expect(page.details["location"]).to eq(resource.location.display_name)
      expect(page.details).to have_key("needs_recycling")
    end

    it "can create page with extra data as standby from a postgres server" do
      project = Project.create(name: "test-project")
      resource = create_postgres_resource(project:, location_id: Location[name: "hetzner-fsn1"].id)
      server = create_postgres_server(resource:, is_representative: false)
      server.strand.update(prog: "Test", label: :napper, stack: [{"deadline_at" => server.strand.time_string(Time.now - 1), "deadline_target" => "start"}])
      server.strand.unsynchronized_run
      page = Page.first
      expect(page).not_to be_nil
      expect(page.details["resource_name"]).to eq(resource.name)
      expect(page.details["role"]).to eq("standby")
      expect(page.details["location"]).to eq(resource.location.display_name)
      expect(page.details).to have_key("needs_recycling")
    end

    it "unregister_deadline resolves existing page for the deadline" do
      st = Strand.create(prog: "Test", label: :napper)
      nx = Prog::Test.new(st)
      page_id = Prog::PageNexus.assemble("dummy-summary", ["Deadline", st.id, st.prog, "napper"], st.ubid, resource_id: st.id).id

      st.stack.first["deadline_target"] = "napper"
      st.stack.first["deadline_at"] = (Time.now - 1).to_s
      st.modified!(:stack)

      nx.unregister_deadline("napper")

      expect(st.stack.first).not_to have_key("deadline_at")
      Strand[page_id].unsynchronized_run
      Strand[page_id].unsynchronized_run
      expect(Page[page_id].resolved_at).not_to be_nil
    end

    it "unregister_deadline clears fields even when no page exists" do
      st = Strand.create(prog: "Test", label: :napper)
      nx = Prog::Test.new(st)
      st.stack.first["deadline_target"] = "napper"
      st.stack.first["deadline_at"] = (Time.now + 60).to_s
      st.modified!(:stack)

      nx.unregister_deadline("napper")

      expect(st.stack.first).not_to have_key("deadline_at")
      expect(st.stack.first).not_to have_key("deadline_target")
      expect(st.stack.first).not_to have_key("deadline_start")
    end

    it "unregister_deadline clears the deadline message" do
      st = Strand.create(prog: "Test", label: :napper)
      nx = Prog::Test.new(st)
      nx.register_deadline("napper", 60, message: "finish napping")
      expect(st.stack.first["deadline_message"]).to eq "finish napping"

      nx.unregister_deadline("napper")

      expect(st.stack.first).not_to have_key("deadline_message")
    end

    it "records the deadline message in the frame" do
      st = Strand.create(prog: "Test", label: :start)
      nx = Prog::Test.new(st)
      nx.register_deadline("pusher2", 60, message: "push things")
      expect(st.stack.first["deadline_message"]).to eq "push things"
    end

    it "uses the deadline message in the page summary when the deadline expires" do
      st = Strand.create(prog: "Test", label: :pusher1)
      st.stack.first["deadline_target"] = "pusher2"
      st.stack.first["deadline_at"] = st.time_string(Time.now - 1)
      st.stack.first["deadline_message"] = "push things"

      expect {
        st.unsynchronized_run
      }.to change { Page.active.count }.from(0).to(1)
      expect(Page.active.first.summary).to eq "#{st.ubid} did not push things within deadline! Test.pusher1 did not reach pusher2 on time"
    end
  end

  describe "prog return matchers" do
    it "handle missing returns" do
      nx = Prog::Test.new(Strand.create(prog: "Test", label: :start))
      expect { expect { nx.start }.to hop("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.start }.to nap(1) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.start }.to exit("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    it "handle unexpected returns" do
      nx = Prog::Test.new(Strand.create(prog: "Test", label: :start))
      expect { expect { nx.smoke_test_0 }.to nap(0) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.smoke_test_0 }.to hop("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.smoke_test_0 }.to exit("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.destroy }.to exit("wrong") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.destroy }.to nap(1) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.destroy }.to hop("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.hop_entry }.to hop("wrong") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.hop_entry }.to nap(1) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect { expect { nx.hop_entry }.to exit("something") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end
  end

  describe "#before_run" do
    let(:st) { Strand.create(prog: "Test", label: "napper") }

    it "hops to destroy if destroy semaphore incremented" do
      Semaphore.incr(st.id, :destroy)

      expect { st.unsynchronized_run }
        .to change(st, :label).from("napper").to("destroy")
      expect { st.unsynchronized_run }
        .to change(st, :exitval).from(nil).to({"msg" => "destroyed"})
    end

    it "hops to destroy if destroy semaphore incremented and run before_destroy" do
      st.update(prog: "Test2", label: "pusher1")
      Semaphore.incr(st.id, :destroy)
      allow(Clog).to receive(:emit).and_call_original
      expect(Clog).to receive(:emit).with("before destroy called")
      expect { st.unsynchronized_run }.to change(st, :exitval).from(nil).to({"msg" => "exiting early due to destroy semaphore"})
    end

    it "does not hop to destroy if destroy semaphore not incremented" do
      expect(Semaphore.where(strand_id: st.id).empty?).to be(true)
      expect { st.unsynchronized_run }
        .not_to change(st, :label)
    end

    it "does not hop to destroy if destroy semaphore incremented" do
      Semaphore.incr(st.id, :destroy)
      Semaphore.incr(st.id, :destroying)
      expect { st.unsynchronized_run }
        .not_to change(st, :label)
    end

    it "fails if destroying semaphore not set on destroy label" do
      st.update(label: "destroy")
      expect {
        st.unsynchronized_run
      }.to raise_error(RuntimeError, "BUG: destroying semaphore not set on destroy label")
    end

    it "pops additional operations from stack" do
      Semaphore.incr(st.id, :destroy)
      Semaphore.incr(st.id, :destroying)
      st.update(stack: [{"link" => ["Test", "napper"]}, {}])
      expect { st.unsynchronized_run }
        .to change { st.reload.retval }.from(nil).to({"msg" => "operation is cancelled due to explicitly requested destruction"})
    end
  end
end

# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Scheduling::Dispatcher do
  subject(:di) { described_class.new(pool_size: 1, telemetry_db:) }

  # Use a mock database for the telemetry database in frozen tests,
  # as it fails with the main database if it is already frozen.
  let(:telemetry_db) { Config.frozen_test? ? Sequel.mock : DB }

  # Seeded locations carry idle LocationNexus strands; drop them so scans see only test strands
  before do
    Strand.where(prog: "LocationNexus").delete(force: true)
  end

  after do
    (@di || di).shutdown_and_cleanup_threads
    Thread.current.name = nil
  end

  def new_dispatcher(**)
    described_class.new(partition_number: 1, listen_timeout: 0.01, pool_size: 1, recheck_seconds: 10, stale_seconds: 20, telemetry_db:, **)
  end

  describe "#initialize" do
    it "reserves a database connection for the metrics reporter" do
      expect(Config).to receive(:db_pool_respirate).and_return(4)
      @di = described_class.new(pool_size: 8, telemetry_db:)
      expect(@di.instance_variable_get(:@thread_data).size).to eq 1
    end

    it "does not reserve a database connection for the metrics reporter when reporting is disabled" do
      expect(Config).to receive(:control_plane_metrics_report_enabled).and_return(false)
      expect(Config).to receive(:db_pool_respirate).and_return(4)
      @di = described_class.new(pool_size: 8, telemetry_db:)
      expect(@di.instance_variable_get(:@thread_data).size).to eq 2
    end
  end

  describe "#handle_disconnects" do
    it "automatically retries block on disconnect error" do
      i = 0
      expect(di).to receive(:sleep).twice
      v = di.handle_disconnects("", db: DB) do
        i += 1
        case i
        when 1
          raise Sequel::DatabaseDisconnectError
        when 2
          raise Sequel::DatabaseConnectionError
        else
          i
        end
      end
      expect(v).to eq 3
    end

    it "raises and emits for other exceptions" do
      expect(Clog).to receive(:emit)
      expect { di.handle_disconnects("foo", db: DB) { raise "bar" } }.to raise_error(RuntimeError)
    end

    it "synchronizes on the given database" do
      db = Sequel.mock
      expect(db).to receive(:synchronize).and_call_original
      expect(di.handle_disconnects("", db:) { 1 }).to eq 1
    end
  end

  describe "#shutdown" do
    it "sets shutting_down flag" do
      expect { di.shutdown }.to change(di, :shutting_down).from(false).to(true)

      # Test idempotent behavior
      2.times { di.shutdown_and_cleanup_threads }
    end
  end

  describe "#num_current_strands" do
    it "returns the number of current strands being handled" do
      expect(di.num_current_strands).to eq 0
      di.instance_variable_get(:@current_strands)["a"] = true
      expect(di.num_current_strands).to eq 1
    end
  end

  describe "#repartition_thread" do
    %w[foo 257].freeze.each do |notification|
      it "emits for respirate NOTIFY #{notification}" do
        t = Thread.new do
          payload = nil
          DB.listen(:respirate) { |_, _, pl| payload = pl }
          payload
        end
        @di = new_dispatcher

        # Wait until dispatcher has started listening and notified
        t.join(5)
        expect(t.value).to eq "1"

        q = Queue.new
        expect(Clog).to receive(:emit).at_least(:once).and_wrap_original do |m, arg|
          q.push(true) if arg == "invalid respirate repartition notification"
          m.call(arg)
        end
        Thread.new { DB.notify(:respirate, payload: notification) }.join(5)
        expect(q.pop(timeout: 5)).to be true
      end
    end

    it "repartitions for new processes and stale processes" do
      # Return last respirate notify payload
      t = Thread.new do
        payload = nil
        DB.listen(:respirate) { |_, _, pl| payload = pl }
        payload
      end

      di = @di = new_dispatcher(recheck_seconds: 0.02)

      # Wait until dispatcher has started listening and notified
      t.join(5)
      expect(t.value).to eq "1"

      partition_setup_q = Queue.new
      args = []
      expect(di).to receive(:setup_prepared_statements).twice.and_wrap_original do |m, **kw|
        args << kw
        m.call(**kw)
        partition_setup_q.push true if args.length == 2
      end

      partition_order_q = Queue.new
      # separate threads so they are not inside a transaction
      Thread.new do
        DB.notify(:respirate, payload: "2")
        partition_order_q.push(true)
      end.join(5)
      Thread.new do
        # Ensure payload 3 notify is after payload 2 notify
        partition_order_q.pop(timeout: 5)
        DB.notify(:respirate, payload: "3")
      end.join(5)

      # Ensure we do not check strand id ranges until after both repartitions have happened
      expect(partition_setup_q.pop(timeout: 5)).to be true
      expect(args).to eq([
        {strand_id_range: "00000000-0000-0000-0000-000000000000"..."80000000-0000-0000-0000-000000000000"},
        {strand_id_range: "00000000-0000-0000-0000-000000000000"..."55555555-0000-0000-0000-000000000000"},
      ])
      args.clear
      partition_removed_q = Queue.new
      partition_times = di.instance_variable_get(:@repartitioner).instance_variable_get(:@partition_times)
      # Manually modify the partition information so that the partitions are treated as stale
      partition_times[3] = partition_times[2] = Time.now - 60

      expect(di).to receive(:setup_prepared_statements).at_least(:once).and_wrap_original do |m, **kw|
        args << kw
        m.call(**kw)
        if kw == {strand_id_range: "00000000-0000-0000-0000-000000000000".."ffffffff-ffff-ffff-ffff-ffffffffffff"}
          partition_removed_q.push true
        end
      end
      expect(partition_removed_q.pop(timeout: 5)).to be true
      t.join(5)
      # Check that after the removal of stale 2 and 3 partitions, we go back to a single partition
      expect(args.last).to eq(strand_id_range: "00000000-0000-0000-0000-000000000000".."ffffffff-ffff-ffff-ffff-ffffffffffff")
    end
  end

  describe "#scan" do
    it "returns empty array if there are no strands ready for running" do
      expect(di.scan).to eq([])
    end

    it "returns array of strands ready for running" do
      Strand.create(prog: "Test", label: "wait_exit")
      st = Strand.first
      expect(di.scan).to eq([])
      st.update(schedule: Time.now + 10)
      expect(di.scan).to eq([])
      st.update(schedule: Time.now - 10)
      expect(di.scan.map(&:id)).to eq([st.id])
    end

    it "excludes the AWS instance terminator strand until it is 30 seconds overdue" do
      st = Strand.create(prog: "Vm::Aws::TerminateInstances", label: "wait", id: Prog::Vm::Aws::TerminateInstances::STRAND_ID)
      st.update(schedule: Time.now - 10)
      expect(di.scan).to eq([])
      st.update(schedule: Time.now - 31)
      expect(di.scan.map(&:id)).to eq([st.id])
    end

    it "does not include strands outside of partition" do
      st = Strand.create(prog: "Test", label: "wait_exit", id: "00000000-0000-0000-0000-000000000000")
      di = @di = new_dispatcher(partition_number: 2)
      di.setup_prepared_statements(strand_id_range: "10000000-0000-0000-0000-000000000000"..."20000000-0000-0000-0000-000000000000")
      st.update(schedule: Time.now - 10)
      expect(di.scan.map(&:id)).to eq([])
    end

    it "includes strands inside of partition" do
      st = Strand.create(prog: "Test", label: "wait_exit", id: "00000000-0000-0000-0000-000000000000")
      di = @di = new_dispatcher
      di.setup_prepared_statements(strand_id_range: "00000000-0000-0000-0000-000000000000"..."10000000-0000-0000-0000-000000000000")
      st.update(schedule: Time.now - 10)
      strands = di.scan
      expect(strands.length).to eq 1
      strand = strands.first
      expect(strand.id).to eq st.id
      expect(strand.respirate_metrics.scheduled).to eq strand.schedule
    end

    it "uses lease time instead of schedule time as scheduled if lease has expired" do
      st = Strand.create(prog: "Test", label: "wait_exit", id: "00000000-0000-0000-0000-000000000000", lease: Time.now - 1)
      di = @di = new_dispatcher
      st.update(schedule: Time.now - 10)
      strands = di.scan
      expect(strands.length).to eq 1
      strand = strands.first
      expect(strand.id).to eq st.id
      expect(strand.respirate_metrics.scheduled).to eq strand.lease
    end

    it "returns empty array when shutting down" do
      di.shutdown
      expect(di.scan).to eq([])
    end
  end

  describe "#scan_old" do
    it "returns empty array for non-partitioned dispatcher" do
      expect(di.scan_old).to eq([])
    end

    it "returns empty array when shutting down" do
      Strand.create(prog: "Test", label: "wait_exit", id: "00000000-0000-0000-0000-000000000000")
      di = @di = new_dispatcher
      di.shutdown
      expect(di.scan_old).to eq([])
    end

    it "includes strands outside of partition, if they are older than old_strand_delay" do
      st = Strand.create(prog: "Test", label: "wait_exit", id: "00000000-0000-0000-0000-000000000000")
      di = @di = new_dispatcher(partition_number: 2)
      st.update(schedule: Time.now - 3)
      expect(di.scan_old.map(&:id)).to eq([])
      st.update(schedule: Time.now - 7)
      expect(di.scan_old.map(&:id)).to eq([st.id])
      di.instance_variable_set(:@current_strand_delay, 10)
      expect(di.scan_old.map(&:id)).to eq([])
      st.update(schedule: Time.now - 24)
      expect(di.scan_old.map(&:id)).to eq([])
      st.update(schedule: Time.now - 26)
      expect(di.scan_old.map(&:id)).to eq([st.id])
    end

    it "excludes the AWS instance terminator strand from old strands until it is 30 seconds overdue" do
      st = Strand.create(prog: "Vm::Aws::TerminateInstances", label: "wait", id: Prog::Vm::Aws::TerminateInstances::STRAND_ID)
      di = @di = new_dispatcher(partition_number: 2)
      st.update(schedule: Time.now - 10)
      expect(di.scan_old.map(&:id)).to eq([])
      st.update(schedule: Time.now - 31)
      expect(di.scan_old.map(&:id)).to eq([st.id])
    end
  end

  describe "#apoptosis_run" do
    it "does not trigger exit if strand runs on time" do
      expect(ThreadPrinter).not_to receive(:run)
      expect(Kernel).not_to receive(:exit!)
      start_queue = Queue.new
      finish_queue = Queue.new
      start_queue.push(true)
      finish_queue.push(true)
      expect(di.apoptosis_run(0, start_queue, finish_queue)).to be true
    end
  end

  describe "#apoptosis_thread" do
    it "triggers thread dumps and exit if the Prog takes too long" do
      exited = false
      expect(ThreadPrinter).to receive(:run)
      expect(Kernel).to receive(:exit!).with(2).and_invoke(->(_) { exited = true })
      di = @di = described_class.new(apoptosis_timeout: 0.05, pool_size: 1, telemetry_db:)
      start_queue = di.instance_variable_get(:@thread_data).dig(0, :start_queue)
      start_queue.push(true)
      t = Time.now
      until exited
        raise "no apoptosis within 1 second" if Time.now - t > 1

        sleep 0.1
      end
      expect(exited).to be true
    end

    it "triggers thread dumps and exit if the there is an exception raised" do
      exited = false
      expect(ThreadPrinter).to receive(:run)
      expect(Kernel).to receive(:exit!).with(2).and_invoke(->(_) { exited = true })
      di = @di = described_class.new(apoptosis_timeout: 0.05, pool_size: 1, telemetry_db:)
      thread_data = di.instance_variable_get(:@thread_data)
      start_queue = thread_data.dig(0, :start_queue)
      finish_queue = thread_data.dig(0, :finish_queue)
      finish_queue.singleton_class.undef_method(:pop)
      start_queue.push(true)
      t = Time.now
      until exited
        raise "no apoptosis within 1 second" if Time.now - t > 1

        sleep 0.1
      end
      expect(exited).to be true
    end
  end

  describe "#start_cohort" do
    it "accepts an array of strands" do
      expect(di.start_cohort([])).to be true
      expect(di.instance_variable_get(:@strand_queue).pop(timeout: 0)).to be_nil
      expect(di.instance_variable_get(:@current_strands)).to be_empty
    end

    it "returns true if there are no strands" do
      expect(di.start_cohort).to be true
      expect(di.instance_variable_get(:@strand_queue).pop(timeout: 0)).to be_nil
      expect(di.instance_variable_get(:@current_strands)).to be_empty
    end

    it "returns false if the dispatcher is shutting down after the scan" do
      Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      expect(di).to receive(:scan).and_wrap_original do |original_method|
        res = original_method.call
        di.shutdown
        res
      end
      expect(di.start_cohort).to be false
      expect(di.instance_variable_get(:@strand_queue).pop(timeout: 0)).to be_nil
      expect(di.instance_variable_get(:@current_strands)).to be_empty
    end

    it "returns true if the dispatcher is shutting down and there are no strands" do
      di.shutdown
      expect(di.start_cohort).to be true
      expect(di.instance_variable_get(:@strand_queue).pop(timeout: 0)).to be_nil
      expect(di.instance_variable_get(:@current_strands)).to be_empty
    end

    it "handles ClosedQueueError when strand queue is closed" do
      Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      di.instance_variable_get(:@strand_queue).close
      expect(di.start_cohort).to be false
    end

    it "returns false and pushes to strand queue if there are strands" do
      st = Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      old_queue = di.instance_variable_get(:@strand_queue)
      new_queue = di.instance_variable_set(:@strand_queue, Queue.new)
      expect(di.start_cohort).to be false
      expect(new_queue.pop(true).id).to eq st.id
      expect(di.instance_variable_get(:@current_strands)).to eq(st.id => true)

      # Check that we don't retrieve strands currently executing
      di.instance_variable_set(:@strand_queue, old_queue)
      expect(di.start_cohort).to be true
      expect(di.instance_variable_get(:@current_strands)).to eq(st.id => true)
    end
  end

  describe "#metrics_thread" do
    def delay_sum(stage)
      control_plane_metric(:respirate_strand_delay_seconds, stage:).fetch("sum")
    end

    it "records each complete strand dispatch and emits metrics every 200 entries" do
      t = Time.now
      metric = Strand::RespirateMetrics.new(t, t + 1, t + 2, t + 3, true, 4, 5)
      incomplete = Strand::RespirateMetrics.new(t, t + 1)
      q = Queue.new
      n = described_class::METRICS_EVERY
      n.times { q.push metric }
      q.push incomplete
      q.push nil
      expect(Clog).to receive(:emit).with("respirate metrics", instance_of(Hash)).and_call_original
      expect { di.metrics_thread(q) }
        .to change { delay_sum("scan") }.by(a_value_within(0.001).of(n))
        .and change { delay_sum("queue") }.by(a_value_within(0.001).of(n))
        .and change { delay_sum("lease") }.by(a_value_within(0.001).of(n))
        .and change { delay_sum("total") }.by(a_value_within(0.001).of(3 * n))
        .and change { control_plane_metric(:respirate_dispatches_total, lease_acquired: "true", old_strand: "false", lease_expired: "false") }.by(n)
      expect(control_plane_metric(:respirate_queue_size)).to eq 4
      expect(control_plane_metric(:respirate_available_workers)).to eq 5
      expect(control_plane_metric(:respirate_current_strand_delay_seconds)).to eq 3
    end
  end

  describe "#metrics_hash" do
    it "takes array of Strand::RespirateMetrics and returns hash of metric information" do
      t = Time.now
      arrays = []
      rm = Strand::RespirateMetrics
      arrays << Array.new(150) { rm.new(t, t + 1, t + 2, t + 3, true, 0, 0) }
      arrays << Array.new(20) { rm.new(t, t + 2, t + 4, t + 7, true, 10, 9) }
      arrays << Array.new(20) { rm.new(t, t + 3, t + 8, t + 12, true, 20, 7) }
      arrays << Array.new(8) { rm.new(t, t + 5, t + 12, t + 21, false, 30, 5) }
      arrays << Array.new(1) { rm.new(t, t + 6, t + 16, t + 29, true, 40, 3, true) }
      arrays << Array.new(1) { rm.new(t, t + 7, t + 20, t + 37, false, 50, 1, true, true) }
      expect(di.metrics_hash(arrays.flatten, 0.5)).to eq({
        available_workers: {average: 1, max: 9, median: 0, p75: 1, p85: 7, p95: 9, p99: 9},
        current_strand_delay: 12.0,
        lease_acquire_percentage: 95.5,
        lease_expired_percentage: 0.5,
        lease_delay: {average: 1.96, max: 17.0, median: 1.0, p75: 3.0, p85: 4.0, p95: 9.0, p99: 13.0},
        old_strand_percentage: 1.0,
        queue_delay: {average: 1.845, max: 13.0, median: 1.0, p75: 2.0, p85: 5.0, p95: 7.0, p99: 10.0},
        queue_size: {average: 4, max: 50, median: 0, p75: 10, p85: 20, p95: 30, p99: 40},
        scan_delay: {average: 1.515, max: 7.0, median: 1.0, p75: 2.0, p85: 3.0, p95: 5.0, p99: 6.0},
        total_delay: {average: 5.32, max: 37.0, median: 3.0, p75: 7.0, p85: 12.0, p95: 21.0, p99: 29.0},
        strand_count: 200,
        strands_per_second: 400,
      })
      expect(di.instance_variable_get(:@current_strand_delay)).to eq 12.0
      expect(di.old_strand_delay).to eq 29.0
    end
  end

  describe "#sleep_duration" do
    it "is 1 when dispatcher is idle" do
      st = Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      q = Queue.new
      expect(st).to receive(:run).and_wrap_original do |m|
        m.call
        q.push true
      end
      di.start_cohort([st])
      expect(q.pop(timeout: 5)).to be true
      Thread.new do
        until di.instance_variable_get(:@thread_data).size == di.instance_variable_get(:@strand_queue).num_waiting
          sleep 0.01
        end
      end.join(5)
      expect(di.sleep_duration).to eq 1
    end

    it "depends on number of available workers and strands per second" do
      st = Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      q = Queue.new
      q2 = Queue.new
      expect(st).to receive(:run).and_wrap_original do |m|
        q.push true
        q2.pop(timeout: 5)
        m.call
      end
      di
      Thread.new do
        until di.instance_variable_get(:@thread_data).size == di.instance_variable_get(:@strand_queue).num_waiting
          sleep 0.01
        end
      end.join(5)
      di.start_cohort([st, st])
      q.pop(timeout: 5)
      expect(di.sleep_duration).to eq 0.75
      di.instance_variable_set(:@strands_per_second, 3)
      expect(di.sleep_duration).to eq 0.25
      di.instance_variable_set(:@strands_per_second, 10)
      expect(di.sleep_duration).to eq 0.1
      di.instance_variable_set(:@strands_per_second, 0.5)
      expect(di.sleep_duration).to eq 1
      q2.push true
    end
  end

  describe "#strand_thread" do
    [true, false].each do |disconnect|
      it "runs strands pushed onto queue#{", handling disconnects" if disconnect}" do
        Strand.create(prog: "Test", label: "napper", schedule: Time.now - 10)
        st = di.scan.first
        strand_queue = Queue.new
        start_queue = Queue.new
        finish_queue = Queue.new
        current_strands = di.instance_variable_get(:@current_strands)
        current_strands[st.id] = true
        session = Net::SSH::Connection::Session.allocate
        expect(session).to receive(:close).and_raise(RuntimeError)
        Thread.current[:clover_ssh_cache] = {nil => session}
        strand_queue.push(st)
        strand_queue.push(nil)
        if disconnect
          expect(st).to receive(:run).and_raise(Sequel::DatabaseDisconnectError)
          expect { di.strand_thread(strand_queue, start_queue, finish_queue) }.to raise_error(Sequel::DatabaseDisconnectError)
        else
          expect(di.strand_thread(strand_queue, start_queue, finish_queue)).to be_nil
        end
        expect(Time.now - st.respirate_metrics.worker_started).to be_within(1).of(0)
        expect(st.respirate_metrics.queue_size).to eq 1
        expect(st.respirate_metrics.available_workers).to eq 0
        expect(start_queue.size).to eq(disconnect ? 1 : 2)
        expect(start_queue.pop(true)).to eq st.ubid
        expect(start_queue.pop(true)).to be_nil unless disconnect
        expect(finish_queue.pop(true)).to be true
        expect(current_strands).to be_empty
        expect(Thread.current[:clover_ssh_cache]).to be_empty
      end
    end
  end

  describe "#run_strand" do
    it "print exceptions if they are raised" do
      ex = begin
        begin
          raise StandardError.new("nested test error")
        rescue
          raise StandardError.new("outer test error")
        end
      rescue => ex
        ex
      end

      st = Strand.create(prog: "Test", label: "wait_exit", schedule: Time.now - 10)
      expect(st).to receive(:run).and_raise(ex)
      telemetry_db

      # Go to the trouble of emitting those exceptions to provoke
      # plausible crashes in serialization.
      expect(Config).to receive(:test?).and_return(false)
      expect($stdout).to receive(:write).with(a_string_matching(/outer test error.*nested test error/))

      start_queue = Queue.new
      finish_queue = Queue.new
      current_strands = di.instance_variable_get(:@current_strands)
      current_strands[st.id] = true
      expect(di.run_strand(st, start_queue, finish_queue)).to eq ex
      expect(start_queue.pop(true)).to eq st.ubid
      expect(finish_queue.pop(true)).to be true
      expect(current_strands).to be_empty
    end

    it "does not print Strand::RunError exceptions, as those are already logged" do
      st = Strand.create(prog: "Test", label: "failer", schedule: Time.now - 10, lease: Time.now - 10)
      telemetry_db

      msgs = []
      expect(Clog).to receive(:emit) do |msg, args|
        msgs << msg
        expect(args[:strand_error][:strand]).to eq st.ubid
      end

      start_queue = Queue.new
      finish_queue = Queue.new
      current_strands = di.instance_variable_get(:@current_strands)
      current_strands[st.id] = true
      expect(di.run_strand(st, start_queue, finish_queue)).to be_a RuntimeError
      expect(start_queue.pop(true)).to eq st.ubid
      expect(finish_queue.pop(true)).to be true
      expect(current_strands).to be_empty

      expect(msgs).to eq ["exception terminates strand run"]
    end
  end
end

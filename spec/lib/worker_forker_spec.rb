# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe WorkerForker, :no_db_transaction do
  # Worker blocks use exit! so that forked processes do not run at_exit
  # hooks (such as rspec and simplecov) inherited from the spec process.

  let(:emitted) { Queue.new }

  before do
    Sequel::DATABASES.each(&:disconnect)
    allow(Clog).to receive(:emit) { |msg, data| emitted.push([msg, data]) }
  end

  after do
    Sequel::DATABASES.each(&:disconnect)
    @run_thread&.join(5)
    [@reader, @writer].each { it&.close unless it&.closed? }
  end

  # Returns the write end of a pipe, which workers use to report their pids
  # and indexes.
  # The parent keeps the write end open, as workers are forked asynchronously.
  def pipe
    @reader, @writer = IO.pipe
    @writer.sync = true
    @writer
  end

  def run_forker(num_workers, poll_interval: 0.01, reap_timeout: 2, &block)
    forker = described_class.new("test", num_workers, poll_interval:, reap_timeout:, &block)
    # Avoid the restart delay in forked workers for quickly restarted workers.
    allow(forker).to receive(:sleep)
    @run_thread = Thread.new { forker.run }
    forker
  end

  # Returns an array of [pid, index] pairs reported by workers.
  def read_workers(count)
    Array.new(count) { @reader.gets.split.map { Integer(it) } }
  end

  def report_worker(writer, index)
    writer.puts "#{Process.pid} #{index}"
  end

  def events_for(events, type)
    events.select { it[0] == "test worker process #{type}" }.map { it[1][:"test_worker_process_#{type}"] }
  end

  def emitted_events
    events = []
    events << emitted.pop until emitted.empty?
    events
  end

  describe "#run" do
    it "runs the block in each worker process, and returns 0 if all workers exit on shutdown" do
      writer = pipe
      forker = run_forker(2) do |index|
        trap(:TERM) { exit!(0) }
        report_worker(writer, index)
        sleep
      end

      workers = read_workers(2).sort_by(&:last)
      pids = workers.map(&:first)
      expect(workers.map(&:last)).to eq [0, 1]
      expect(pids.uniq.size).to eq 2
      expect(pids).not_to include(Process.pid)

      forker.shutdown!
      expect(@run_thread.value).to eq 0

      events = emitted_events
      expect(events_for(events, "start")).to contain_exactly({pid: pids[0], index: 0}, {pid: pids[1], index: 1})
      expect(events_for(events, "exit")).to contain_exactly(
        {pid: pids[0], index: 0, exitstatus: 0, termsig: nil},
        {pid: pids[1], index: 1, exitstatus: 0, termsig: nil},
      )
    end

    it "restarts worker processes that exit, reusing the index of the exited worker" do
      writer = pipe
      forker = run_forker(2) do |index|
        if index == 0
          report_worker(writer, index)
          exit!(3)
        end

        trap(:TERM) { exit!(0) }
        report_worker(writer, index)
        sleep
      end

      # One report from the long running worker, and three from the
      # repeatedly restarted worker.
      workers = read_workers(4)
      long_running, restarted = workers.partition { it[1] == 1 }
      expect(long_running.size).to eq 1
      expect(restarted.map(&:last)).to eq [0, 0, 0]
      expect(restarted.map(&:first).uniq.size).to eq 3

      forker.shutdown!
      expect(@run_thread.value).to eq 0

      exits = events_for(emitted_events, "exit")
      expect(exits).to include(
        {pid: restarted[0][0], index: 0, exitstatus: 3, termsig: nil},
        {pid: restarted[1][0], index: 0, exitstatus: 3, termsig: nil},
        {pid: long_running[0][0], index: 1, exitstatus: 0, termsig: nil},
      )
    end

    it "kills workers that do not exit on shutdown within the reap timeout, and returns 1" do
      writer = pipe
      forker = run_forker(2, reap_timeout: 0.2) do |index|
        trap(:TERM) {}
        report_worker(writer, index)
        sleep
      end

      pids = read_workers(2).sort_by(&:last).map(&:first)
      forker.shutdown!
      expect(@run_thread.value).to eq 1

      # The final reap thread may still be reaping the killed workers.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      exits = []
      while exits.size < 2 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        exits.concat(events_for(emitted_events, "exit"))
        sleep 0.01
      end
      expect(exits).to contain_exactly(
        {pid: pids[0], index: 0, exitstatus: nil, termsig: 9},
        {pid: pids[1], index: 1, exitstatus: nil, termsig: 9},
      )
    end
  end

  describe "#shutdown!" do
    it "does nothing if already shutting down" do
      forker = described_class.new("test", 1) {}
      expect(forker.shutdown!).to be_a(Thread::Queue)
      expect(Process).not_to receive(:kill)
      expect(forker.shutdown!).to be_nil
    end
  end

  describe "#exited_worker_process_info" do
    it "returns nil if there are no child processes" do
      forker = described_class.new("test", 1) {}
      expect(Process).to receive(:wait2).with(-1, Process::WNOHANG).and_raise(Errno::ECHILD)
      expect(forker.exited_worker_process_info).to be_nil
    end
  end

  describe "#start_worker" do
    it "calls the block with the worker index in the forked process" do
      indexes = []
      forker = described_class.new("test", 2) { indexes << it }
      expect(Process).to receive(:fork).twice.and_yield.and_return(1234567, 1234568)
      expect(forker).not_to receive(:sleep)
      forker.start_workers
      expect(indexes).to eq [0, 1]
      expect(forker.instance_variable_get(:@workers)).to eq(1234567 => 0, 1234568 => 1)
    end

    def restart_worker(forker, pid)
      forker.reap_worker(pid, instance_double(Process::Status, pid:, exitstatus: 1, termsig: nil))
      forker.start_worker
    end

    it "sleeps for random seconds before calling the block if the worker is restarted within the delay period" do
      indexes = []
      forker = described_class.new("test", 1) { indexes << it }
      expect(Process).to receive(:fork).twice.and_yield.and_return(1234567, 1234568)
      expect(forker).to receive(:clock_time).and_return(100, 100 + described_class::CRASHED_WORKER_START_DELAY_WITHIN_SECONDS - 1)
      forker.start_worker
      expect(forker).to receive(:rand).with(described_class::CRASHED_WORKER_START_DELAY_RANGE).and_return(5)
      expect(forker).to receive(:sleep).with(5)
      restart_worker(forker, 1234567)
      expect(indexes).to eq [0, 0]
      expect(forker.instance_variable_get(:@workers)).to eq(1234568 => 0)
    end

    it "does not sleep before calling the block if the worker is restarted after the delay period" do
      indexes = []
      forker = described_class.new("test", 1) { indexes << it }
      expect(Process).to receive(:fork).twice.and_yield.and_return(1234567, 1234568)
      expect(forker).to receive(:clock_time).and_return(100, 100 + described_class::CRASHED_WORKER_START_DELAY_WITHIN_SECONDS)
      expect(forker).not_to receive(:sleep)
      forker.start_worker
      restart_worker(forker, 1234567)
      expect(indexes).to eq [0, 0]
    end

    it "tracks restart times separately for each worker index" do
      indexes = []
      forker = described_class.new("test", 2) { indexes << it }
      expect(Process).to receive(:fork).exactly(3).times.and_yield.and_return(1234567, 1234568, 1234569)
      expect(forker).to receive(:clock_time).and_return(100, 100 + described_class::CRASHED_WORKER_START_DELAY_WITHIN_SECONDS, 110 + described_class::CRASHED_WORKER_START_DELAY_WITHIN_SECONDS)
      expect(forker).not_to receive(:sleep)
      forker.start_workers
      restart_worker(forker, 1234567)
      expect(indexes).to eq [0, 1, 0]
    end
  end

  describe "#reap_worker" do
    it "ignores processes that are not workers" do
      forker = described_class.new("test", 1) {}
      expect(Clog).not_to receive(:emit)
      expect(forker.reap_worker(1234567, nil)).to be_nil
      expect(forker.instance_variable_get(:@worker_indexes)).to eq [0]
    end
  end

  describe "#final_reap_kill" do
    it "ignores workers that have already been reaped" do
      forker = described_class.new("test", 2) {}
      forker.instance_variable_get(:@workers).merge!(1234567 => 0, 1234568 => 1)
      expect(Process).to receive(:kill).with(:KILL, 1234567).and_raise(Errno::ESRCH)
      expect(Process).to receive(:kill).with(:KILL, 1234568)
      expect(forker.signal_workers(:KILL)).to eq [1234567, 1234568]
    end
  end
end

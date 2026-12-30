# frozen_string_literal: true

class WorkerForker
  CRASHED_WORKER_START_DELAY_WITHIN_SECONDS = 180
  CRASHED_WORKER_START_DELAY_RANGE = 1.0...10

  def initialize(app_name, num_workers, poll_interval: 1, reap_timeout: 5, &block)
    @num_workers = num_workers.clamp(1, nil)
    @workers = {}
    @worker_indexes = Array.new(num_workers) { it }.reverse!
    @last_restart_clocktimes = Array.new(num_workers)
    @block = block
    @shutdown_queue = Queue.new
    @shutdown = false
    @poll_interval = poll_interval
    @reap_timeout = reap_timeout
    @start_emit_msg = "#{app_name} worker process start"
    @exit_emit_msg = "#{app_name} worker process exit"
    @start_emit_key = :"#{app_name}_worker_process_start"
    @exit_emit_key = :"#{app_name}_worker_process_exit"
  end

  def shutdown!
    return if @shutdown
    @shutdown = true
    signal_workers
    @shutdown_queue.push(true)
  end

  # Runs the block in a separate process for each worker.
  # Restarts worker processes that fail.
  def run
    until @shutdown
      start_workers
      wait_for_shutdown
      reap_workers
    end

    final_reap
  end

  def signal_workers(signal = :TERM)
    @workers.keys.each do |pid|
      Process.kill(signal, pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def start_workers
    while @workers.size < @num_workers
      start_worker
    end
  end

  def start_worker
    index = @worker_indexes.pop
    last_restart_clock_time = @last_restart_clocktimes[index]
    new_clock_time = @last_restart_clocktimes[index] = clock_time
    pid = Process.fork do
      Signal.trap(:INT, "DEFAULT")
      Signal.trap(:TERM, "DEFAULT")
      if last_restart_clock_time && (new_clock_time - last_restart_clock_time < CRASHED_WORKER_START_DELAY_WITHIN_SECONDS)
        sleep(rand(CRASHED_WORKER_START_DELAY_RANGE))
      end
      @block.call(index)
    end
    @workers[pid] = index
    log_worker_start(pid, index)
  end

  def wait_for_shutdown
    @shutdown_queue.pop(timeout: @poll_interval)
  end

  def reap_workers
    while (info = exited_worker_process_info)
      reap_worker(*info)
    end
  end

  def exited_worker_process_info
    Process.wait2(-1, Process::WNOHANG)
  rescue Errno::ECHILD
    nil
  end

  def reap_worker(pid, status)
    if (index = @workers.delete(pid))
      @worker_indexes.push(index)
      log_worker_exit(status, index)
    end
  end

  def log_worker_start(pid, index)
    Clog.emit(@start_emit_msg, {@start_emit_key => {pid:, index:}})
  end

  def log_worker_exit(status, index)
    Clog.emit(@exit_emit_msg, {@exit_emit_key => {pid: status.pid, index:, exitstatus: status.exitstatus, termsig: status.termsig}})
  end

  def final_reap_thread
    Thread.new { final_reap_workers }
  end

  def final_reap_workers
    reap_worker(*Process.wait2) until @workers.empty?
  end

  def final_reap
    signal_workers

    thread = final_reap_thread
    thread.join(@reap_timeout)

    if @workers.empty?
      0
    else
      signal_workers(:KILL)
      thread.join(@reap_timeout / 10.0)
      1
    end
  end

  def clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end

# frozen_string_literal: true

class WorkerForker
  def initialize(app_name, num_workers, poll_interval: 1, reap_timeout: 2.2, &block)
    @num_workers = num_workers.clamp(1, nil)
    @workers = {}
    @worker_indexes = Array.new(num_workers) { it }.reverse!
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

  def signal_workers
    pids = @workers.keys
    Process.kill(:TERM, *pids) unless pids.empty?
  end

  def start_workers
    while @workers.size < @num_workers
      start_worker
    end
  end

  def start_worker
    index = @worker_indexes.pop
    pid = Process.fork do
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

  def final_reap_kill
    @workers.keys.each do |pid|
      Process.kill(:KILL, pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def final_reap
    signal_workers

    thread = final_reap_thread
    thread.join(@reap_timeout)

    if @workers.empty?
      0
    else
      final_reap_kill
      thread.join(@reap_timeout / 10.0)
      1
    end
  end
end

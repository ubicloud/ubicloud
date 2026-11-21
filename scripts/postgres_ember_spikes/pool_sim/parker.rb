# frozen_string_literal: true

# Experiment only. Blanks: pause through cloud-hypervisor's API, then push out
# to swap, once; a claim resumes them on the host. Live embers: push out to swap once they have been idle
# for 10 s, and again only after real activity, so that a guest's background
# wakeups don't cause a park, fault, park loop.
require "json"
require "socket"

SLICE = "/sys/fs/cgroup/ember.slice"
IDLE_SECONDS = 10
IDLE_CPU_MS = 30
ACTIVE_CPU_MS = 300

def kinds
  JSON.parse(File.read("/var/lib/ember/state.json")).to_h { |i, e| [format("emslot%04d", i.to_i), e["kind"]] }
rescue JSON::ParserError, Errno::ENOENT
  {}
end

def pause_vm(slot)
  socket = UNIXSocket.new("/vm/#{slot}/ch-api.sock")
  socket.write("PUT /api/v1/vm.pause HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n")
  ready = IO.select([socket], nil, nil, 10)
  status = ready ? socket.readpartial(4096).lines.first.to_s.split[1].to_i : 0
  socket.close
  (200..299).cover?(status)
rescue SystemCallError, IOError
  false
end

state = Hash.new { |h, k| h[k] = {usage: [], parked: false, frozen: false} }
queue = Queue.new
counts = Hash.new(0)
lock = Mutex.new
4.times do
  Thread.new do
    loop do
      cg, kind = queue.pop
      current = begin
        File.read("#{cg}/memory.current").to_i
      rescue
        next
      end
      amount = [current - 4 * 1024 * 1024, 0].max
      system("timeout", "30", "sh", "-c", "echo #{amount} > #{cg}/memory.reclaim", err: File::NULL)
      lock.synchronize { counts[($?.exitstatus == 124) ? "#{kind}_timeout" : kind] += 1 }
    end
  end
end

last_log = Time.now
loop do
  now = Time.now
  slot_kinds = kinds
  live = Dir["#{SLICE}/emslot*.service"]
  state.select! { |cg, _| live.include?(cg) }
  live.each do |cg|
    s = state[cg]
    kind = slot_kinds[File.basename(cg, ".service")]
    if kind == "blank"
      next if s[:frozen]
      next unless pause_vm(File.basename(cg, ".service"))
      s[:frozen] = true
      queue << [cg, "blank"]
      next
    end
    # Claimed (the host thawed it) or anything else: track activity.
    s[:frozen] = false
    usage = begin
      File.read("#{cg}/cpu.stat")[/usage_usec (\d+)/, 1].to_i
    rescue
      next
    end
    s[:usage] << [now, usage]
    s[:usage].shift while s[:usage].size > 1 && now - s[:usage].first[0] > IDLE_SECONDS
    span = now - s[:usage].first[0]
    used_ms = (usage - s[:usage].first[1]) / 1000.0
    next if kind != "ember" || ENV["PARK_LIVE"] != "1"
    if span >= IDLE_SECONDS - 1 && used_ms < IDLE_CPU_MS && !s[:parked]
      queue << [cg, "ember"]
      s[:parked] = true
    elsif used_ms >= ACTIVE_CPU_MS
      s[:parked] = false
    end
  end
  if now - last_log >= 10
    ram = live.sum { |cg|
      begin
        File.read("#{cg}/memory.current").to_i
      rescue
        0
      end
    } / 1048576
    swap = live.sum { |cg|
      begin
        File.read("#{cg}/memory.swap.current").to_i
      rescue
        0
      end
    } / 1048576
    frozen = state.count { |_, v| v[:frozen] }
    parked = state.count { |_, v| v[:parked] }
    puts "#{now.strftime("%T")} vms=#{live.size} paused=#{frozen} live_parked=#{parked} parks: blank=#{counts["blank"]} ember=#{counts["ember"]} timeouts=#{counts["blank_timeout"] + counts["ember_timeout"]} queued=#{queue.size} ram=#{ram}MiB swap=#{swap}MiB"
    $stdout.flush
    last_log = now
  end
  sleep 1
end

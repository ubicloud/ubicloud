# frozen_string_literal: true

# Experiment only: shrink running embers on this host, as /etc/ember/trim.json
# says:
#   flush       inflate the balloon to inflate_mib, then deflate it, so the guest
#               drops its file cache and free pages and the host frees them;
#               flush_after seconds after an ember is first seen, then every
#               flush_every seconds
#   high_mib    a memory.high cap per ember, high_after seconds after it is first
#               seen (with zswap on, the overflow is compressed rather than
#               written out)
#   reclaim_target_mib
#               instead of a cap: every reclaim_every seconds, ask the kernel
#               to reclaim whatever an ember holds above the target, from this
#               daemon, so the VM itself is never throttled
#   zswap_writeback
#               0 keeps each ember's swapped pages compressed in RAM, never on
#               disk
require "json"
require "socket"

counts = Hash.new(0)
lock = Mutex.new

SLICE = "/sys/fs/cgroup/ember.slice"
CONFIG = "/etc/ember/trim.json"

def config
  JSON.parse(File.read(CONFIG))
rescue Errno::ENOENT, JSON::ParserError
  {}
end

def live_embers
  JSON.parse(File.read("/var/lib/ember/state.json"))
    .select { |_, e| e["kind"] == "ember" }
    .keys.map { |i| format("emslot%04d", i.to_i) }
rescue Errno::ENOENT, JSON::ParserError
  []
end

def resize_balloon(slot, bytes)
  socket = UNIXSocket.new("/vm/#{slot}/ch-api.sock")
  body = JSON.generate({"desired_balloon" => bytes})
  socket.write("PUT /api/v1/vm.resize HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" \
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
  IO.select([socket], nil, nil, 10) && socket.readpartial(4096)
  socket.close
  true
rescue SystemCallError, IOError
  false
end

first_seen = {}
last_flush = {}
high_set = {}
last_reclaim = {}
writeback_set = {}
queue = Queue.new
reclaims = Queue.new
4.times do
  Thread.new do
    loop do
      slot, amount = reclaims.pop
      system("timeout", "20", "sh", "-c", "echo #{amount} > #{SLICE}/#{slot}.service/memory.reclaim", err: File::NULL)
      lock.synchronize { counts["reclaims"] += 1 }
    end
  end
end
8.times do
  Thread.new do
    loop do
      slot, inflate = queue.pop
      ok = resize_balloon(slot, inflate)
      sleep 3
      ok &&= resize_balloon(slot, 0)
      lock.synchronize { counts[ok ? "flushes" : "flush_failures"] += 1 }
    end
  end
end

last_log = Time.now
loop do
  now = Time.now
  cfg = config
  live = live_embers.select { |s| File.exist?("#{SLICE}/#{s}.service") }
  [first_seen, last_flush, high_set, last_reclaim, writeback_set].each { |h| h.select! { |s, _| live.include?(s) } }
  live.each do |slot|
    first_seen[slot] ||= now
    age = now - first_seen[slot]
    if cfg["flush"] && age >= cfg.fetch("flush_after", 30) &&
        (last_flush[slot].nil? || now - last_flush[slot] >= cfg.fetch("flush_every", 300))
      last_flush[slot] = now
      queue << [slot, cfg.fetch("inflate_mib", 220) * 1024 * 1024]
    end
    if cfg.key?("zswap_writeback") && !writeback_set[slot]
      begin
        File.write("#{SLICE}/#{slot}.service/memory.zswap.writeback", cfg["zswap_writeback"].to_s)
        writeback_set[slot] = true
      rescue SystemCallError
        nil
      end
    end
    target = cfg.fetch("reclaim_target_mib", 0) * 1024 * 1024
    if target.positive? && age >= cfg.fetch("high_after", 60) &&
        (last_reclaim[slot].nil? || now - last_reclaim[slot] >= cfg.fetch("reclaim_every", 10))
      last_reclaim[slot] = now
      current = begin
        File.read("#{SLICE}/#{slot}.service/memory.current").to_i
      rescue
        0
      end
      reclaims << [slot, current - target] if current > target + 8 * 1024 * 1024
    end
    high = cfg.fetch("high_mib", 0)
    if high.positive? && age >= cfg.fetch("high_after", 60) && !high_set[slot]
      begin
        File.write("#{SLICE}/#{slot}.service/memory.high", (high * 1024 * 1024).to_s)
        high_set[slot] = true
        counts["highs"] += 1
      rescue SystemCallError
        nil
      end
    end
  end
  if now - last_log >= 10
    puts "#{now.strftime("%T")} embers=#{live.size} flushes=#{counts["flushes"]} failures=#{counts["flush_failures"]} highs=#{counts["highs"]} reclaims=#{counts["reclaims"]} queued=#{queue.size + reclaims.size}"
    $stdout.flush
    last_log = now
  end
  sleep 2
end

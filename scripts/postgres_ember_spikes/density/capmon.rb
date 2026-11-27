# frozen_string_literal: true

# Experiment only: every 10 s, what memory caps are doing to the ember VMs on
# this host: totals, throttling (memory.high events), each cgroup's own memory
# stall time, swap and zswap traffic, refaults, and the host's zswap pool.
require "json"

SLICE = "/sys/fs/cgroup/ember.slice"
ZSWAP = "/sys/kernel/debug/zswap"

def embers
  JSON.parse(File.read("/var/lib/ember/state.json"))
    .select { |_, e| e["kind"] == "ember" }
    .keys.map { |i| "#{SLICE}/#{format("emslot%04d", i.to_i)}.service" }
    .select { |cg| File.exist?(cg) }
rescue JSON::ParserError, Errno::ENOENT
  []
end

def read_kv(path)
  File.read(path).lines.to_h { |l|
    k, v = l.split
    [k, v.to_i]
  }
rescue SystemCallError
  {}
end

def pressure(path)
  File.read(path).lines.to_h { |l| [l.split.first, l[/avg10=([\d.]+)/, 1].to_f] }
rescue SystemCallError
  {}
end

def debugfs(name) = begin
  File.read("#{ZSWAP}/#{name}").to_i
rescue
  0
end

STATS = %w[zswpout zswpin zswpwb pswpin pswpout pgmajfault workingset_refault_anon workingset_refault_file].freeze
previous = {}
loop do
  cgs = embers
  totals = Hash.new(0)
  some = []
  full = []
  high_events = 0
  over_high = 0
  cgs.each do |cg|
    current = begin
      File.read("#{cg}/memory.current").to_i
    rescue
      0
    end
    totals["current"] += current
    totals["zswap"] += begin
      File.read("#{cg}/memory.zswap.current").to_i
    rescue
      0
    end
    totals["swap"] += begin
      File.read("#{cg}/memory.swap.current").to_i
    rescue
      0
    end
    high = begin
      File.read("#{cg}/memory.high").strip
    rescue
      "max"
    end
    over_high += 1 if high != "max" && current > high.to_i
    events = read_kv("#{cg}/memory.events")
    stat = read_kv("#{cg}/memory.stat")
    prev = previous[cg] || {}
    high_events += events["high"].to_i - prev.fetch("high", events["high"].to_i)
    STATS.each { |k| totals[k] += stat[k].to_i - prev.fetch(k, stat[k].to_i) }
    p = pressure("#{cg}/memory.pressure")
    some << p["some"].to_f
    full << p["full"].to_f
    previous[cg] = STATS.to_h { |k| [k, stat[k].to_i] }.merge("high" => events["high"].to_i)
  end
  previous.select! { |cg, _| cgs.include?(cg) }
  mib = ->(b) { b / 1048576 }
  avg = ->(a) { a.empty? ? 0 : (a.sum / a.size).round(1) }
  host = pressure("/proc/pressure/memory")
  puts format("%s vms=%d mem=%dMiB zswap=%dMiB swap=%dMiB over_high=%d high_events=%d cg_psi_some avg=%.1f max=%.1f full avg=%.1f max=%.1f " \
    "zswpout=%d zswpin=%d zswpwb=%d pswpout=%d pswpin=%d majflt=%d refault_anon=%d refault_file=%d " \
    "pool=%dMiB stored=%dMiB written_back=%d host_psi_some=%.1f full=%.1f",
    Time.now.strftime("%T"), cgs.size, mib.call(totals["current"]), mib.call(totals["zswap"]), mib.call(totals["swap"]), over_high, high_events,
    avg.call(some), some.max.to_f, avg.call(full), full.max.to_f,
    totals["zswpout"], totals["zswpin"], totals["zswpwb"], totals["pswpout"], totals["pswpin"], totals["pgmajfault"],
    totals["workingset_refault_anon"], totals["workingset_refault_file"],
    debugfs("pool_total_size") / 1048576, debugfs("stored_pages") * 4 / 1024, debugfs("written_back_pages"),
    host["some"].to_f, host["full"].to_f)
  $stdout.flush
  sleep 10
end

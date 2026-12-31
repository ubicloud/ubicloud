# frozen_string_literal: true

ENV["RACK_ENV"] = "test"

require "json"
require_relative "../ubid"

output_filename = "spec/monitor-smoke-test-output-"

fd_map = lambda do |i|
  {:in => :close, [:out, :err] => "#{output_filename}#{i}"}
end

monitor_pids = [
  Process.spawn({"DYNO" => "monitor.2"}, "bin/monitor", **fd_map.call(0)),
  Process.spawn({"PS" => "monitor.3"}, "bin/monitor", **fd_map.call(1)),
  Process.spawn("bin/monitor", "4", **fd_map.call(2)),
  Process.spawn("bin/monitor", **fd_map.call(3)),
]

num_processes = monitor_pids.length
num_workers = Integer(ENV.fetch("MONITOR_NUM_WORKERS", "1"))
num_partitions = num_processes * num_workers

partition_range = lambda do |partition_number, partitions|
  partition_size = (16**8) / partitions.to_r
  boundary = ->(i) { "%08x-0000-0000-0000-000000000000" % (i * partition_size).to_i }
  finish = (partition_number == partitions) ? "ffffffff-ffff-ffff-ffff-ffffffffffff" : boundary.call(partition_number)
  [boundary.call(partition_number - 1), finish]
end

required_ranges = (1..num_partitions).map { partition_range.call(it, num_partitions) }

output_filenames = Array.new(num_processes) { |i| "#{output_filename}#{i}" }
read_output = -> { output_filenames.map { File.exist?(it) ? File.read(it) : "" }.join }
scan_ranges = ->(output) { output.scan(/"range":"([-0-9a-f]+)\.\.\.?([-0-9a-f]+)"/) }

resources = %w[vp down evloop mc2].freeze.map { UBID.generate_vanity("et", "mr", it).to_s }
resource_output_keys = %w[got_pulse metrics_export_success].freeze

not_ready = lambda do
  output = read_output.call
  unless (missing_ranges = required_ranges - scan_ranges.call(output)).empty?
    next "missing monitor repartition ranges: #{missing_ranges}"
  end

  lines = output.split("\n")
  missing = resources.flat_map do |r|
    resource_output_keys.filter_map do |key|
      "#{r} #{key}" unless lines.any? { it.include?(r) && it.include?(key) }
    end
  end
  next "missing monitor resource output: #{missing}" unless missing.empty?

  "missing monitor metrics output" unless output.include?("monitor_metrics")
end

min_seconds = 10
max_seconds = 90
start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
elapsed = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time }

print("monitor smoke test: ")
until elapsed.call >= min_seconds && !(reason = not_ready.call)
  if elapsed.call > max_seconds
    puts
    warn "monitor processes not ready after #{max_seconds} seconds: #{reason}"
    Process.kill(:KILL, *monitor_pids)
    exit 1
  end
  print "."
  sleep 1
end
printf("finished after %0.1f seconds, shutting down processes\n", elapsed.call)

shutdown_seconds = 10
Process.kill(:TERM, *monitor_pids)
clean = nil
Thread.new do
  monitor_pids.each do
    Process.waitpid(it)
    clean = false unless $?.success?
  end
  clean = true if clean.nil?
end.join(shutdown_seconds)

unless clean
  warn "Not all monitor processes shutdown cleanly within #{shutdown_seconds} seconds"
  exit 1
end

possible_ranges = (1..num_partitions).flat_map do |partitions|
  (1..partitions).map { partition_range.call(it, partitions) }
end

min_repartitions = num_partitions
max_repartitions = num_partitions * (num_partitions + 1) / 2

output = read_output.call
ranges = scan_ranges.call(output)
ranges.each do
  next if possible_ranges.include?(it)

  warn "unexpected monitor repartition range: #{it}"
  exit 1
end
unless ranges.length.between?(min_repartitions, max_repartitions)
  warn "unexpected number of monitor repartitions (should be #{min_repartitions}-#{max_repartitions}): #{ranges.length}"
  warn output
  exit 1
end
unless (missing_ranges = required_ranges - ranges).empty?
  warn "not all required monitor repartition ranges present: #{missing_ranges}"
  exit 1
end

up, down, evloop, mc2 = resources

lines = {}
output.split("\n").each do |line|
  next if line.include?("monitor_repartition")

  resource = resources.find { line.include?(it) } || :other
  begin
    data = JSON.parse(line)
  rescue JSON::ParserError
    warn "Unexpected/non-JSON monitor output line:"
    warn line
    warn ""
    warn "Full output:"
    warn output
    raise
  end
  data.delete("time")
  (lines[resource] ||= []) << data
end
lines.each_value(&:uniq!).each_value { it.sort_by!(&:inspect) }

{
  up => ["up", 1],
  evloop => ["up", 1],
  mc2 => ["up", 2],
  down => ["down", 1],
}.each do |r, (reading, count)|
  expected_lines = Array.new(lines[r].size - 1) do
    {"got_pulse" => {"ubid" => r, "pulse" => {"reading" => reading, "reading_rpt" => it + 1}}, "message" => "Got new pulse."}
  end
  # MonitorResourceStub has no scrapes to measure, so it never sets the byte count.
  expected_lines << {"metrics_export_success" => {"ubid" => r, "count" => count, "bytes" => nil, "streak" => 1}, "message" => "Metrics export has finished."}
  unless lines[r] == expected_lines
    warn "unexpected lines for #{r}: #{lines[r]}"
    exit 1
  end
end

other_lines = lines[:other].group_by { (it.keys - ["message"]).sort }
worker_starts = other_lines.delete(["monitor_worker_process_start"]) || []
worker_exits = other_lines.delete(["monitor_worker_process_exit"]) || []

unless other_lines.keys == [["monitor_metrics"]]
  warn "unexpected other lines: #{lines[:other]}"
  exit 1
end

unless worker_starts.length == num_partitions
  warn "unexpected number of monitor worker process starts (should be #{num_partitions}): #{worker_starts}"
  exit 1
end

worker_start_pids = worker_starts.map { it["monitor_worker_process_start"]["pid"] }.sort
worker_exit_pids = worker_exits.map { it["monitor_worker_process_exit"]["pid"] }.sort
unless worker_exit_pids == worker_start_pids && worker_exits.all? { it["monitor_worker_process_exit"]["exitstatus"] == 0 }
  warn "not all monitor worker processes exited cleanly: #{worker_exits}"
  exit 1
end

puts "all checks passed!"
output_filenames.each { File.delete(it) }

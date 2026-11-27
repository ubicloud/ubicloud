# frozen_string_literal: true

# Experiment only: a few databases watched from the inside. Holds their
# connections, and every 20 s times a small query and reads the guest's own
# memory pressure, free memory, file cache and major faults.
#   ruby probe.rb LABEL [COUNT]
require "pg"
require "securerandom"

label = ARGV.fetch(0)
count = Integer(ARGV.fetch(1, "4"))
conns = Array.new(count) do |i|
  name = "probe-#{label}-#{i}-#{SecureRandom.hex(2)}"
  PG.connect("postgres://postgres:#{SecureRandom.hex(12)}@#{name}.agentic-pg.labs.ubicloud.app/postgres?sslmode=require&connect_timeout=60")
end
conns.each { |c| c.exec("CREATE TABLE t AS SELECT g, md5(g::text) v FROM generate_series(1, 50000) g") }
$stdout.sync = true
previous = {}
loop do
  conns.each_with_index do |c, i|
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c.exec("SELECT count(*) FROM t WHERE v LIKE 'ab%'")
    ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
    psi = c.exec("SELECT pg_read_file('/proc/pressure/memory')").getvalue(0, 0)[/some avg10=([\d.]+)/, 1]
    mem = c.exec("SELECT pg_read_file('/proc/meminfo')").getvalue(0, 0)
    free = mem[/MemFree:\s+(\d+)/, 1].to_i / 1024
    cached = mem[/^Cached:\s+(\d+)/, 1].to_i / 1024
    majflt = c.exec("SELECT pg_read_file('/proc/vmstat')").getvalue(0, 0)[/pgmajfault (\d+)/, 1].to_i
    puts format("%s probe%d query=%dms guest_psi_some=%s free=%dMiB cached=%dMiB guest_majflt+=%d",
      Time.now.strftime("%T"), i, ms, psi, free, cached, majflt - previous.fetch(i, majflt))
    previous[i] = majflt
  rescue PG::Error => e
    puts "#{Time.now.strftime("%T")} probe#{i} ERROR #{e.message.lines.first&.strip}"
  end
  sleep 20
end

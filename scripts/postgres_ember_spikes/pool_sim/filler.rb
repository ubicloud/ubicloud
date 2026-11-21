# frozen_string_literal: true

# Experiment only: keep the warm pool at its target with several creates at
# once, using the pool's own add_blank. The host's create permits turn away
# what it can't take, and those are retried after a short wait.
require "./loader"

TARGET = Integer(ARGV.fetch(0, "2000"))
WORKERS = Integer(ARGV.fetch(1, "16"))

pool = EmberPool.first
prog = Prog::Ember::Pool.new(Strand[pool.id])
host = VmHost.first
template = prog.send(:newest_template, host)
lock = Mutex.new
wanted = 0

refresh = -> {
  lock.synchronize { wanted = [TARGET - pool.reload.blanks_held, host.ember.free_slots].min }
}
refresh.call

WORKERS.times.each do
  Thread.new do
    loop do
      take = lock.synchronize { (wanted > 0) ? (wanted -= 1) : nil }
      unless take
        sleep 0.5
        next
      end
      prog.add_blank(host, template)
    rescue => e
      warn "filler: #{e.class}: #{e.message[0, 120]}"
      sleep 0.5
    end
  end
end

last = Time.now
last_held = pool.blanks_held
loop do
  sleep 2
  refresh.call
  next if Time.now - last < 10
  held = pool.blanks_held
  puts format("%s held=%d net=%+.1f/s free_slots=%d", Time.now.strftime("%T"),
    held, (held - last_held) / (Time.now - last), host.ember.free_slots)
  $stdout.flush
  last = Time.now
  last_held = held
end

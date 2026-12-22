# frozen_string_literal: true

ENV["RACK_ENV"] = "test"

require_relative "../loader"

strand_id = Prog::Vm::Aws::TerminateInstances::STRAND_ID
raise "strand already exists" if Strand[strand_id]
Strand.create(id: strand_id, prog: "Vm::Aws::TerminateInstances", label: "wait", schedule: Time.now - 1)

r, w = IO.pipe
output = +""
child_pid = Process.spawn("bin/aws-instance-terminator", :in => :close, [:out, :err] => w)
w.close
Thread.new { output << r.read.to_s }
kill_child = ->(signal) do
  Process.kill(signal, child_pid)
rescue Errno::ESRCH
  nil
end
at_exit do
  Semaphore.where(strand_id:).delete(force: true)
  Strand.where(id: strand_id).delete(force: true)
  kill_child.call(:KILL) if child_pid
end

deadline = Time.now + 20
sleep 0.1 until Strand[strand_id].schedule > Time.now + 5 || Time.now > deadline
raise "strand was not rescheduled: #{output}" unless Strand[strand_id].schedule > Time.now + 5

kill_child.call(:TERM)
reap_queue = Queue.new
Thread.new do
  Process.waitpid(child_pid)
  reap_queue.push($?)
end
status = reap_queue.pop(timeout: 5)
unless status&.exitstatus == 0
  kill_child.call(:KILL)
  raise "aws-instance-terminator did not exit cleanly: #{output}"
end
child_pid = nil

puts "passed!"

# frozen_string_literal: true

# A no-operation prog for testing.
class Prog::Test < Prog::Base
  subject_is :sshable
  semaphore :test_semaphore, :destroy
  frame_reader :test_level

  label def start
  end

  private def fib(n)
    if n < 2
      1
    else
      fib(n - 2) + fib(n - 1)
    end
  end

  megabyte = (" " * 1024 * 1024)

  3.times do |n|
    n1 = n + 1
    label(define_method(:"smoke_test_#{n1}") do
      when_test_semaphore_set? do
        decr_test_semaphore
        dynamic_hop :"smoke_test_#{n}"
      end

      incr_test_semaphore

      # CPU
      fib(rand(15...25))

      # IO
      rand(20).times do
        File.write(File::NULL, megabyte)
      end

      print n1
      nap rand
    end)
  end

  label def smoke_test_0
    nap 1000
  end

  label def pusher1
    pop "1" if retval
    push Prog::Test, {test_level: "2"}, :pusher2
  end

  label def pusher2
    pop test_level if retval
    push Prog::Test, {test_level: "3"}, :pusher3
  end

  label def pusher3
    pop test_level
  end

  label def hop_pusher
    hop_push :hop_pushed, Prog::Test, new_frame: {test_level: "2"}, label: :pusher3
  end

  label def hop_pushed
    pop "hop_push returned #{retval["msg"]}"
  end

  label def hop_push_defaults
    hop_push "hop_pushed", Prog::Test
  end

  label def hop_entry
    hop_hop_exit
  end

  label def hop_exit
    pop({msg: "hop finished"})
  end

  label def nap_hopper
    nap_hop(123, :hop_exit)
  end

  label def reaper
    # below loop is only for ensuring we are able to process reaped strands
    reap(reaper: :exitval.to_proc)
  end

  label def reap_exit_no_children
    reap { pop({msg: "reap_exit_no_children"}) }
  end

  label def reap_when_idle
    reap(nap: 5, fallthrough: :when_idle)
    pop({msg: "reap_when_idle"})
  end

  label def reap_emit_reaped_children
    reaper = lambda do |child|
      Clog.emit("child exit", strand_exited: {strand: [child.exitval["msg"], child.ubid]})
    end
    reap(reaper:)
  end

  label def failer
    fail "failure"
  end

  label def napper
    nap(123)
  end

  label def zero_napper
    nap(0)
  end

  label def late_signal_napper
    Semaphore.incr(strand.id, "late_signal")
    nap(123)
  end

  label def snap_signal_napper
    incr_test_semaphore
    nap(123)
  end

  label def popper
    pop({msg: "popped"})
  end

  label def invalid_hop
    dynamic_hop "hop_exit"
  end

  label def invalid_hop_target
    dynamic_hop :black_hole
  end

  label def bud_napper
    bud self.class, frame, :napper
    hop_reaper
  end

  label def budder
    bud self.class, frame, :popper
    hop_reaper
  end

  label def increment_semaphore
    incr_test_semaphore
    nap 1
  end

  label def decrement_semaphore
    decr_test_semaphore
    nap 1
  end

  label def nap_with_expired_deadline
    register_deadline("pusher2", -10, message: "reach pusher2")
    nap(10)
  end

  label def set_expired_deadline
    register_deadline("pusher2", -1, message: "reach pusher2")
    hop_pusher1
  end

  label def set_expired_no_page_deadline
    register_deadline("pusher2", -1, page: false, message: "reach pusher2")
    hop_pusher1
  end

  label def set_expired_warning_deadline
    register_deadline("pusher2", -1, page: "warning", message: "reach pusher2")
    hop_pusher1
  end

  label def extend_deadline
    register_deadline("pusher2", 1, allow_extension: true, message: "reach pusher2")
    hop_pusher1
  end

  label def extend_deadline_with_limit
    register_deadline("pusher2", 10 * 60, allow_extension: 30 * 60, message: "reach pusher2")
    hop_pusher1
  end

  label def set_popping_deadline1
    push Prog::Test, {}, :set_popping_deadline2
  end

  label def set_popping_deadline_via_bud
    bud Prog::Test, {}, :set_popping_deadline2
    hop_reaper
  end

  label def set_popping_deadline2
    register_deadline("pusher2", -1, message: "reach pusher2")
    hop_popper
  end

  label def bad_pop
    pop nil
  end

  label def push_subject_id
    push Prog::Test, {"subject_id" => "70b633b7-1d24-4526-a47f-d2580597d53f"}
  end

  label def callee_find_current_prog
    find_current_prog
    pop ""
  end

  def find_current_prog
    Base.current_prog
  end

  label def destroy
    pop "destroyed"
  end

  def transaction_around_run?
    !strand.label.start_with?("deferred_transaction_")
  end

  label def deferred_transaction_napper
    Clog.emit("deferred_transaction_napper outside transaction")
    nap(123)
  end

  label def start_transaction_hopper
    start_transaction { hop_hop_exit }
  end

  label def start_transaction_no_flow_control
    start_transaction {}
  end

  label def deferred_transaction_hopper
    Clog.emit("deferred_transaction_hopper outside transaction")
    start_transaction do
      Clog.emit("deferred_transaction_hopper inside transaction")
      hop_hop_exit
    end
  end

  label def deferred_transaction_nested_hopper
    Clog.emit("deferred_transaction_nested_hopper outside transaction")
    start_transaction do
      start_transaction_if_needed do
        Clog.emit("deferred_transaction_nested_hopper inside transaction")
        hop_hop_exit
      end
    end
  end

  label def start_transaction_if_needed_hopper
    start_transaction_if_needed do
      Clog.emit("start_transaction_if_needed_hopper inside transaction")
      hop_hop_exit
    end
  end

  label def deferred_transaction_direct_hopper
    Clog.emit("deferred_transaction_direct_hopper outside transaction")
    hop_hop_exit
  end

  label def deferred_transaction_popper
    Clog.emit("deferred_transaction_popper outside transaction")
    pop({msg: "popped"})
  end

  label def deferred_transaction_no_flow_control
    start_transaction {}
  end

  label def deferred_transaction_invalid_transaction
    DB.transaction { nap 1 }
  end

  label def deferred_transaction_nested_label
    deferred_transaction_napper
  end

  label def deferred_transaction_decrement_semaphore
    decr_test_semaphore
    nap 1
  end

  label def deferred_transaction_invalid_insert
    DB[:semaphore].insert(id: Semaphore.generate_uuid, strand_id: strand.id, name: "test_semaphore") && nap(1)
  end

  label def deferred_transaction_invalid_update
    strand.this.update(label: "deferred_transaction_invalid_update") && nap(1)
  end

  label def deferred_transaction_invalid_delete
    DB[:semaphore].where(strand_id: strand.id).delete && nap(1)
  end
end

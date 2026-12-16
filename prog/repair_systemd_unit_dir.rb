# frozen_string_literal: true

class Prog::RepairSystemdUnitDir < Prog::Base
  subject_is :sshable, :vm_host
  semaphore :cancel
  frame_accessor :accepting_before_repair

  UNIT = "repair_systemd_unit_dir"
  LEAK_MIN_DIR_BYTES = 256 * 1024
  HOST_NEXUS_BUSY_SEMAPHORES = %w[patch reboot graceful_reboot hardware_reset].freeze

  # A VM's units start with its inhost name: "vm" and the next 6 characters
  # of its UBID, which never contain i, l, o or u. Its slice is
  # <family>_<inhost name>.slice.
  VM_UNIT_PATTERN = '(^|_)vm[0-9a-hjkmnp-tv-z]{6}[.-]|^prep_|\.tmp$'

  SCRIPT = <<~SH
    set -euo pipefail
    dir=/etc/systemd/system

    fail() { echo "repair failed: $*" >&2; exit 1; }
    trap 'echo "repair failed: line $LINENO: $BASH_COMMAND" >&2' ERR

    reload_times() {
      for i in 1 2 3; do systemctl daemon-reload; done
      journalctl --no-pager -o cat _PID=1 -g 'Reloading finished' -n 3 | paste -sd ' ' || true
    }
    failed_units() { systemctl --failed --no-legend --plain | awk '{print $1}' | sort; }

    [ ! -e "$dir.new" ] || fail "$dir.new exists"

    other=$(ls -f "$dir" | grep -cvE '^\\.\\.?$|\\.lock$' || true)
    [ "$other" -le 1000 ] || fail "$other entries in $dir are not lock files"

    stale=$(ls -f "$dir" | grep -v '\\.lock$' | grep -E '#{VM_UNIT_PATTERN}' | paste -sd ' ' || true)
    [ -z "$stale" ] || fail "stale VM units in $dir: $stale"

    failed_before=$(failed_units)
    before=$(reload_times)

    nice -n 19 ionice -c3 find "$dir" -maxdepth 1 -name '*.lock' -delete

    cp -a "$dir" "$dir.new"
    python3 -c 'import ctypes, os, sys
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renameat2(-100, b"/etc/systemd/system.new", -100, b"/etc/systemd/system", 2) != 0:
        sys.exit("renameat2 failed: " + os.strerror(ctypes.get_errno()))'
    diff -r --no-dereference "$dir" "$dir.new"

    size=$(stat -c %s "$dir")
    [ "$size" -lt #{LEAK_MIN_DIR_BYTES} ] || fail "$dir is still $size bytes"

    after=$(reload_times)
    state=$(systemctl is-system-running || true)
    new_failed=$(comm -13 <(echo "$failed_before") <(failed_units) | paste -sd ' ')
    [ -z "$new_failed" ] || fail "units failed after the swap: $new_failed"

    rm -rf "$dir.new"
    echo "repaired: $dir is $size bytes, system is $state, reloads before: $before; after: $after"
  SH

  label def start
    pop "no leak" if sshable.cmd("stat -c %s /etc/systemd/system").to_i < LEAK_MIN_DIR_BYTES

    Semaphore.incr(vm_host.id, :repair_systemd_unit_dir, wake: false)
    hop_wait_drained
  end

  label def wait_drained
    when_cancel_set? do
      restore_allocation_state
      finish "cancelled"
    end

    # A patch's graceful reboot puts the host back into rotation.
    if vm_host.allocation_state == "accepting"
      vm_host.update(allocation_state: "draining")
      self.accepting_before_repair = true
    end

    nap 60 unless vm_host.vms_dataset.empty? && vm_host.slices_dataset.empty? && host_nexus_idle?

    register_deadline(nil, 30 * 60, message: "finish repairing /etc/systemd/system")
    sshable.d_run(UNIT, "sudo", "bash", "-s", stdin: SCRIPT)
    hop_repair
  end

  label def repair
    case (state = sshable.d_check(UNIT))
    when "Succeeded"
      result = result_line
      sshable.d_clean(UNIT)
      restore_allocation_state
      finish result
    when "Failed"
      result = result_line
      sshable.d_clean(UNIT)
      finish result
    when "InProgress"
      nap 15
    else
      finish "repair failed: unit is #{state}"
    end
  end

  def finish(msg)
    vm_host.decr_repair_systemd_unit_dir
    pop msg
  end

  def host_nexus_idle?
    host_strand = vm_host.strand
    host_strand.label == "wait" && host_strand.semaphores_dataset.where(name: HOST_NEXUS_BUSY_SEMAPHORES).empty?
  end

  def restore_allocation_state
    vm_host.update(allocation_state: "accepting") if accepting_before_repair
  end

  def result_line
    line = sshable.cmd("sudo journalctl -u :unit -o cat --no-pager -n 50", unit: UNIT).lines.grep(/\Arepair(ed| failed): /).last
    line ? line.chomp : "repair failed: no result in the journal"
  end
end

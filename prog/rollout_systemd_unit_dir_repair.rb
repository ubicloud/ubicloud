# frozen_string_literal: true

class Prog::RolloutSystemdUnitDirRepair < Prog::Base
  semaphore :pause, :destroy
  frame_reader :concurrency, :todo, :in_progress, :repaired, :skipped, :failed

  def self.assemble(concurrency:, vm_host_ids: nil, started_by: nil)
    ds = VmHost.where(location_id: Location::GITHUB_RUNNERS_ID)
    ds = ds.where(id: vm_host_ids) if vm_host_ids
    todo = ds.order(:created_at).select_map(:id)
    fail "vm_host_ids must be ids of runner hosts" if vm_host_ids && todo.size != vm_host_ids.uniq.size

    Strand.create(
      prog: "RolloutSystemdUnitDirRepair",
      label: "wait",
      stack: [{
        "todo" => todo,
        "in_progress" => [],
        "repaired" => {},
        "skipped" => [],
        "failed" => {},
        "concurrency" => concurrency,
        "started_by" => started_by,
      }],
    )
  end

  label def wait
    when_destroy_set? do
      todo.clear
      Semaphore.incr(strand.children_dataset.select(:id), "cancel")
      decr_destroy
    end

    reaper = lambda do |child|
      host_id = child.stack.first["subject_id"]
      msg = child.exitval["msg"]
      Clog.emit("systemd unit dir repair finished", systemd_unit_dir_repair: {vm_host_ubid: UBID.to_ubid(host_id), result: msg})
      in_progress.delete(host_id)
      case msg
      when "no leak"
        skipped << host_id
      when "cancelled"
        nil
      when /\Arepaired: /
        repaired[host_id] = msg
      else
        failed[host_id] = msg
        ubid = UBID.to_ubid(host_id)
        Prog::PageNexus.assemble("#{ubid} failed in systemd unit dir repair: #{msg}", ["SystemdUnitDirRepairFailed", strand.id, host_id], [strand.ubid, ubid], resource_id: host_id, severity: "warning")
        incr_pause unless pause_set?
      end
    end

    reap(fallthrough: true, reaper:) do
      pop "rollout finished" if todo.empty?
    end

    unless pause_set?
      todo.shift(concurrency - in_progress.size).each do |host_id|
        bud Prog::RepairSystemdUnitDir, {"subject_id" => host_id}
        in_progress << host_id
      end
    end

    strand.modified!(:stack)
    nap 60
  end
end

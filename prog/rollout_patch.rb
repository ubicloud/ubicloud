# frozen_string_literal: true

class Prog::RolloutPatch < Prog::Base
  semaphore :pause, :destroy
  frame_reader :concurrency, :custom_kernel_version, :todo, :in_progress, :completed, :failed

  def self.assemble(vm_host_ids:, concurrency:, custom_kernel_version: nil, started_by: nil)
    vm_host_ids = vm_host_ids.uniq
    hosts = VmHost.where(id: vm_host_ids).select_map([:os_version, :arch])
    fail "vm_host_ids must be ids of existing hosts" unless hosts.size == vm_host_ids.size

    if custom_kernel_version
      hosts.uniq.each do |os_version, arch|
        unless Prog::Vm::HostNexus::CUSTOM_KERNELS.key?([os_version, arch, custom_kernel_version])
          fail "No custom kernel #{custom_kernel_version} for #{os_version} #{arch}"
        end
      end
    end

    Strand.create(
      prog: "RolloutPatch",
      label: "wait",
      stack: [{
        "todo" => vm_host_ids,
        "in_progress" => [],
        "completed" => [],
        "failed" => {},
        "concurrency" => concurrency,
        "custom_kernel_version" => custom_kernel_version,
        "started_by" => started_by,
      }],
    )
  end

  label def wait
    pop "rollout cancelled" if destroy_set?

    idle = Sequel.&({label: "wait"}, ~Semaphore.where(strand_id: Sequel[:strand][:id], name: %w[patch graceful_reboot]).exists)
    hosts = Strand.where(id: todo + in_progress).select_hash(:id, [Sequel.as(idle, :idle), :stack])
    in_progress.reject! do |id|
      host_idle, stack = hosts[id]
      next true unless stack
      next false unless host_idle || stack.any? { it["deadline_notified"] }

      if !host_idle
        failed[id] = "vm host did not finish the patch within deadline"
      elsif (msg = unexpected_kernel(id))
        failed[id] = msg
        ubid = UBID.to_ubid(id)
        Prog::PageNexus.assemble("#{ubid} failed in patch rollout: #{msg}", ["RolloutPatchFailed", strand.id, id], [strand.ubid, ubid], resource_id: id, severity: "warning")
      else
        completed << id
        next true
      end
      incr_pause unless pause_set?
      true
    end
    todo.select! { hosts.key?(it) }
    strand.modified!(:stack)

    nap 60 * 60 if pause_set?
    pop "rollout completed" if todo.empty? && in_progress.empty?

    starting = todo.select { hosts.dig(it, 0) }.first(concurrency - in_progress.size)
    unless starting.empty?
      Prog::Vm::HostNexus.set_custom_kernel_version(starting, custom_kernel_version) unless custom_kernel_version.nil?
      VmHost.incr_patch(starting)
      todo.replace(todo - starting)
      in_progress.concat(starting)
    end

    nap 60
  end

  def unexpected_kernel(vm_host_id)
    return if custom_kernel_version.nil?

    signature = VmHost[vm_host_id].sshable.cmd("cat /proc/version_signature").strip
    return if custom_kernel_version ? signature.include?("#{custom_kernel_version}-generic") : !signature.include?("+ubi")

    "vm host runs an unexpected kernel: #{signature}"
  end
end

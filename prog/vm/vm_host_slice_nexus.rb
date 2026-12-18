# frozen_string_literal: true

class Prog::Vm::VmHostSliceNexus < Prog::Base
  subject_is :vm_host_slice

  def self.assemble_with_host(name, vm_host, family:, allowed_cpus:, memory_gib:, is_shared: false)
    DB.transaction do
      vm_host_slice = VmHostSlice.create(
        name:,
        is_shared:,
        family:,
        cores: 0,
        total_cpu_percent: 0,
        used_cpu_percent: 0,
        total_memory_gib: memory_gib,
        used_memory_gib: 0,
        vm_host_id: vm_host.id,
      )

      # This will update the CPU allocation as well as total_cpu_percent and cores values
      vm_host_slice.set_allowed_cpus(allowed_cpus)

      Strand.create_with_id(vm_host_slice, prog: "Vm::VmHostSliceNexus", label: "prep")
    end
  end

  def host
    @host ||= vm_host_slice.vm_host
  end

  def transaction_around_run?
    false
  end

  label def prep
    name = vm_host_slice.name
    case host.sshable.cmd("common/bin/daemonizer --check prep_:name", name:)
    when "Succeeded"
      host.sshable.cmd("common/bin/daemonizer --clean prep_:name", name:, log: :on_error)
      hop_wait
    when "NotStarted", "Failed"
      d_command = NetSsh.command("sudo host/bin/setup-slice prep :inhost_name :allowed_cpus_cgroup", inhost_name:, allowed_cpus_cgroup: vm_host_slice.allowed_cpus_cgroup)
      host.sshable.cmd("common/bin/daemonizer :d_command prep_:name", name:, d_command:, log: :on_error)
    end

    nap 1
  end

  label def wait
    when_start_after_host_reboot_set? do
      register_deadline(:wait, 5 * 60, message: "start after host reboot")
      hop_start_after_host_reboot
    end

    when_checkup_set? do
      unless available?
        register_deadline("wait", 2 * 60, message: "become available")
        hop_unavailable
      end

      start_transaction do
        decr_checkup
        nap 6 * 60 * 60
      end
    end

    nap 6 * 60 * 60
  end

  label def unavailable
    # If the slice becomes unavailable due to host unavailability, it first needs to
    # go through start_after_host_reboot state to be able to recover.
    when_start_after_host_reboot_set? do
      start_transaction do
        incr_checkup
        hop_start_after_host_reboot
      end
    end

    if available?
      start_transaction do
        decr_checkup
        hop_wait
      end
    end

    nap 30
  end

  label def destroy
    decr_destroy

    host.sshable.cmd("sudo host/bin/setup-slice delete :inhost_name", inhost_name:, log: :on_error)

    start_transaction do
      VmHost.dataset.where(id: host.id).update(
        used_cores: Sequel[:used_cores] - vm_host_slice.cores,
        used_hugepages_1g: Sequel[:used_hugepages_1g] - vm_host_slice.total_memory_gib,
      )

      vm_host_slice.destroy

      pop "vm_host_slice destroyed"
    end
  end

  label def start_after_host_reboot
    host.sshable.cmd("sudo host/bin/setup-slice recreate-unpersisted :inhost_name", inhost_name:)

    start_transaction do
      decr_start_after_host_reboot
      hop_wait
    end
  end

  def available?
    available = false
    host.sshable.start_fresh_session do |session|
      available = vm_host_slice.up? session
    end

    available
  rescue
    false
  end

  def inhost_name
    @inhost_name ||= vm_host_slice.inhost_name
  end
end

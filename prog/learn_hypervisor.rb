# frozen_string_literal: true

class Prog::LearnHypervisor < Prog::Base
  subject_is :vm

  def self.assemble(vm_id)
    fail "No existing Vm" unless Vm[vm_id]

    Strand.create(prog: "LearnHypervisor", label: "start", stack: [{"subject_id" => vm_id}])
  end

  def self.learn(vm, sshable)
    unit = sshable.cmd("sudo cat /etc/systemd/system/:inhost_name.service", inhost_name: vm.inhost_name)

    hypervisor = if (version = unit[%r{/opt/cloud-hypervisor/v([^/]+)/cloud-hypervisor}, 1])
      Hypervisor.first(name: "ch", version:)
    elsif unit.include?("qemu-system-")
      Hypervisor.first(name: "qemu")
    end

    vm.update(hypervisor_id: hypervisor.id) if hypervisor
    hypervisor
  end

  label def start
    register_deadline("start", 30 * 60, message: "finish learning hypervisor")

    pop "exiting as Vm destroyed" unless vm

    hypervisor = self.class.learn(vm, vm.vm_host.sshable)
    fail "Could not determine hypervisor in use for #{vm}" unless hypervisor

    pop "learned #{hypervisor.admin_label} for #{vm}"
  end
end

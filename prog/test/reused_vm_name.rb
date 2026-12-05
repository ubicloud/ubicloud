# frozen_string_literal: true

class Prog::Test::ReusedVmName < Prog::Test::Base
  frame_reader :vm_host_id, :project_id, :subnet_id
  frame_accessor :vm_id

  def self.assemble(vm_host)
    DB.transaction do
      project = Project.create(name: "reused-vm-name-test")
      subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "reused-vm-name-subnet", location_id: vm_host.location_id).subject

      Strand.create(
        prog: "Test::ReusedVmName",
        label: "create_vm_with_stale_units",
        stack: [{
          "vm_host_id" => vm_host.id,
          "project_id" => project.id,
          "subnet_id" => subnet.id,
        }],
      )
    end
  end

  label def create_vm_with_stale_units
    self.vm_id = Prog::Vm::Nexus.assemble_with_sshable(project_id,
      sshable_unix_user: "ubi",
      size: "standard-4",
      private_subnet_id: subnet_id,
      location_id: vm_host.location_id,
      arch: vm_host.arch,
      force_host_id: vm_host.id,
      enable_ip4: true).id

    service = "#{vm.inhost_name}.service"
    slice = "#{vm.family}_#{vm.inhost_name}.slice"
    service_file, slice_file = [service, slice].map { File.join("/etc/systemd/system", it) }
    host = vm_host.sshable
    host.write_file(slice_file, "[Slice]\nAllowedCPUs=0\n")
    host.write_file(service_file, "[Service]\nType=oneshot\nSlice=#{slice}\nExecStart=/bin/false\n")
    host.cmd("sudo systemctl daemon-reload && ! sudo systemctl start :service && sudo rm :service_file :slice_file", service:, service_file:, slice_file:)

    state = host.cmd("systemctl show -p ActiveState --value :service", service:).strip
    need_reload = host.cmd("systemctl show -p NeedDaemonReload --value :service :slice", service:, slice:).split
    fail_test "Stale units of VM #{vm.ubid} are #{state} and NeedDaemonReload=#{need_reload}, expected failed and [yes, yes]" unless state == "failed" && need_reload == ["yes", "yes"]

    hop_wait_vm
  end

  label def wait_vm
    nap 10 unless vm.display_state == "running"
    verify_vm_systemd_units(vm)
    hop_push :reinstall_units, Prog::Test::VmHostSlices, new_frame: {"slice_ids" => [vm.vm_host_slice_id]}
  end

  label def reinstall_units
    vm.incr_update_spdk_dependency
    hop_wait_units_reinstalled
  end

  label def wait_units_reinstalled
    nap 5 if vm.update_spdk_dependency_set? || vm.strand.label != "wait"
    verify_vm_systemd_units(vm)
    vm.incr_destroy
    hop_destroy_subnet
  end

  label def destroy_subnet
    nap 5 if Vm[vm_id]
    PrivateSubnet[subnet_id].tap { |ps| ps.firewalls.each(&:destroy) }.incr_destroy
    hop_wait_subnet_destroyed
  end

  label def wait_subnet_destroyed
    nap 5 if PrivateSubnet[subnet_id]
    Project[project_id].destroy
    pop "Reused VM name tests finished!"
  end

  label def failed
    nap 15
  end

  def vm
    @vm ||= Vm[vm_id]
  end

  def vm_host
    @vm_host ||= VmHost[vm_host_id]
  end
end

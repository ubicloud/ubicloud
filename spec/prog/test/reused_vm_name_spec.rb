# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Test::ReusedVmName do
  subject(:prog) { described_class.new(described_class.assemble(vm_host)) }

  let(:vm_host) { create_vm_host(location_id: Location::HETZNER_FSN1_ID, total_cpus: 48, total_cores: 48, used_cores: 2, total_hugepages_1g: 375, used_hugepages_1g: 16) }
  let(:project) { Project[prog.frame["project_id"]] }

  def create_running_vm(**)
    vm = create_vm(project_id: project.id, vm_host_id: vm_host.id, **)
    slice = create_vm_host_slice(name: "standard_#{vm.inhost_name}", vm_host_id: vm_host.id)
    vm.update(vm_host_slice_id: slice.id)
    Strand.create_with_id(vm, prog: "Vm::Metal::Nexus", label: "wait")
    Sshable.create_with_id(vm)
    refresh_frame(prog, new_values: {"vm_id" => vm.id})
    vm
  end

  def expect_systemd_units_verified(vm)
    vm_service, dnsmasq_service = ["#{vm.inhost_name}.service", "#{vm.inhost_name}-dnsmasq.service"]
    slice = vm.vm_host_slice.inhost_name
    host_sshable = prog.vm.vm_host.sshable
    expect(host_sshable).to receive(:_cmd).with("systemctl show -p LoadState -p ActiveState -p NeedDaemonReload -p ControlGroup -p MainPID #{vm_service} #{dnsmasq_service} #{slice}").and_return(
      ["/#{slice}/#{vm_service}", "/#{slice}/#{dnsmasq_service}", "/#{slice}"].map { |cgroup|
        "MainPID=1234\nLoadState=loaded\nActiveState=active\nNeedDaemonReload=no\nControlGroup=#{cgroup}\n"
      }.join("\n"),
    )
    expect(host_sshable).to receive(:_cmd).with("cat /proc/1234/cgroup").and_return("0::/#{slice}/#{vm_service}\n")
  end

  describe ".assemble" do
    it "creates a project and a subnet and stages the strand" do
      st = described_class.assemble(vm_host)
      expect(st.label).to eq("create_vm_with_stale_units")
      frame = st.stack.first
      expect(frame).to include("vm_host_id" => vm_host.id)
      expect(PrivateSubnet[frame["subnet_id"]].project_id).to eq(frame["project_id"])
    end
  end

  describe "#create_vm_with_stale_units" do
    def run_label(need_reload)
      host_commands = []
      expect(prog.vm_host.sshable).to receive(:_cmd).exactly(5).times do |cmd, stdin: nil|
        host_commands << [cmd, stdin]
        if cmd.include?("ActiveState")
          "failed\n"
        elsif cmd.include?("NeedDaemonReload")
          need_reload
        end
      end
      yield
      vm = Vm[prog.frame["vm_id"]]
      service, slice = ["#{vm.inhost_name}.service", "standard_#{vm.inhost_name}.slice"]
      expect(host_commands).to eq([
        ["sudo tee /etc/systemd/system/#{slice} > /dev/null", "[Slice]\nAllowedCPUs=0\n"],
        ["sudo tee /etc/systemd/system/#{service} > /dev/null", "[Service]\nType=oneshot\nSlice=#{slice}\nExecStart=/bin/false\n"],
        ["sudo systemctl daemon-reload && ! sudo systemctl start #{service} && sudo rm /etc/systemd/system/#{service} /etc/systemd/system/#{slice}", nil],
        ["systemctl show -p ActiveState --value #{service}", nil],
        ["systemctl show -p NeedDaemonReload --value #{service} #{slice}", nil],
      ])
      vm
    end

    it "creates a standard-4 VM after stale units with its name and hops to wait_vm" do
      vm = run_label("yes\n\nyes\n") {
        expect { prog.create_vm_with_stale_units }.to hop("wait_vm")
      }
      expect(vm.display_size).to eq("standard-4")
      expect(vm.strand.stack.first["force_host_id"]).to eq(vm_host.id)
      expect(vm.private_subnets.map(&:id)).to eq([prog.frame["subnet_id"]])
    end

    it "fails if the stale units do not need a reload" do
      vm = run_label("no\n\nyes\n") {
        expect { prog.create_vm_with_stale_units }.to hop("failed")
      }
      expect(prog.strand.reload.exitval).to eq({"msg" => "Stale units of VM #{vm.ubid} are failed and NeedDaemonReload=[\"no\", \"yes\"], expected failed and [yes, yes]"})
    end
  end

  describe "#wait_vm" do
    it "naps until the VM is running" do
      create_running_vm(display_state: "creating")
      expect { prog.wait_vm }.to nap(10)
    end

    it "verifies the units and pushes VmHostSlices" do
      vm = create_running_vm
      expect_systemd_units_verified(vm)
      expect { prog.wait_vm }.to hop("start", "Test::VmHostSlices") {
        it.strand_update_args[:stack].first.values_at("slice_ids", "link") == [[vm.vm_host_slice_id], ["Test::ReusedVmName", "reinstall_units"]]
      }
    end
  end

  describe "#reinstall_units" do
    it "reinstalls the systemd units of the VM and hops to wait_units_reinstalled" do
      vm = create_running_vm
      expect { prog.reinstall_units }.to hop("wait_units_reinstalled")
      expect(Semaphore.where(strand_id: vm.id, name: "update_spdk_dependency").count).to eq(1)
    end
  end

  describe "#wait_units_reinstalled" do
    it "naps while the units are not reinstalled yet" do
      vm = create_running_vm
      vm.incr_update_spdk_dependency
      expect { prog.wait_units_reinstalled }.to nap(5)
    end

    it "naps while the VM is not back in wait" do
      vm = create_running_vm
      vm.strand.update(label: "update_spdk_dependency")
      expect { prog.wait_units_reinstalled }.to nap(5)
    end

    it "verifies the systemd units, destroys the VM and hops to destroy_subnet" do
      vm = create_running_vm
      expect_systemd_units_verified(vm)
      expect { prog.wait_units_reinstalled }.to hop("destroy_subnet")
      expect(Semaphore.where(strand_id: vm.id, name: "destroy").count).to eq(1)
    end
  end

  describe "#destroy_subnet" do
    it "naps while the VM exists" do
      create_running_vm
      expect { prog.destroy_subnet }.to nap(5)
    end

    it "destroys the subnet and its firewalls when the VM is gone" do
      refresh_frame(prog, new_values: {"vm_id" => Vm.generate_uuid})
      subnet = PrivateSubnet[prog.frame["subnet_id"]]
      expect(subnet.firewalls.count).to eq(1)
      expect { prog.destroy_subnet }.to hop("wait_subnet_destroyed")
      expect(subnet.reload.firewalls.count).to eq(0)
      expect(Semaphore.where(strand_id: subnet.id, name: "destroy").count).to eq(1)
    end
  end

  describe "#wait_subnet_destroyed" do
    it "naps while the subnet exists" do
      expect { prog.wait_subnet_destroyed }.to nap(5)
    end

    it "destroys the project and pops when the subnet is gone" do
      project_id = Project.create(name: "empty-project").id
      refresh_frame(prog, new_values: {"project_id" => project_id, "subnet_id" => PrivateSubnet.generate_uuid})
      expect { prog.wait_subnet_destroyed }.to exit({"msg" => "Reused VM name tests finished!"})
      expect(Project[project_id]).to be_nil
    end
  end

  describe "#failed" do
    it "naps" do
      expect { prog.failed }.to nap(15)
    end
  end
end

# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Vm do
  subject(:vm) { described_class.new(display_state: "creating", created_at: Time.now) }

  describe "#display_state" do
    let(:vm) {
      v = create_vm(display_state: "creating")
      Strand.create_with_id(v, prog: "Vm::Nexus", label: "wait")
      v
    }

    it "returns deleting if destroy semaphore increased" do
      vm.incr_destroy
      expect(vm.display_state).to eq("deleting")
    end

    it "returns deleting if destroying semaphore increased" do
      vm.incr_destroying
      expect(vm.display_state).to eq("deleting")
    end

    it "returns restarting if restart semaphore increased" do
      vm.incr_restart
      expect(vm.display_state).to eq("restarting")
    end

    it "returns starting if start semaphore increased" do
      vm.incr_start
      expect(vm.display_state).to eq("starting")
    end

    it "returns starting if at start_after_stop_label" do
      vm.strand.update(label: "start_after_stop")
      expect(vm.display_state).to eq("starting")
    end

    it "returns stopping if stop semaphore increased" do
      vm.incr_stop
      expect(vm.display_state).to eq("stopping")
    end

    it "returns stopping if stopping semaphore increased" do
      vm.incr_stopping
      expect(vm.display_state).to eq("stopping")
    end

    it "returns stopped if at stopped label" do
      vm.strand.update(label: "stopped")
      expect(vm.display_state).to eq("stopped")
    end

    it "returns stopped by admin if admin_stop semaphore increased" do
      vm.incr_admin_stop
      expect(vm.display_state).to eq("stopped by admin")
    end

    it "returns unavailable if strand is at unavailable label" do
      vm.strand.update(label: "unavailable")
      expect(vm.display_state).to eq("unavailable")
    end

    it "returns waiting for capacity if semaphore increased" do
      vm.incr_waiting_for_capacity
      expect(vm.display_state).to eq("waiting for capacity")
    end

    it "returns no capacity available if it's waiting capacity more than 15 minutes" do
      vm.update(created_at: Time.now - 16 * 60)
      vm.incr_waiting_for_capacity
      expect(vm.display_state).to eq("no capacity available")
    end

    it "return same if semaphores not increased" do
      expect(vm.display_state).to eq("creating")
    end
  end

  describe "#observe_provisioned" do
    def provision_sum(stage, provider:, arch:, runner:, family: "")
      control_plane_metric(:vm_provision_duration_seconds, provider:, stage:, arch:, family:, runner:).fetch("sum")
    end

    it "records allocation and provisioning durations by host family and returns them for logging" do
      now = Time.now
      host = create_vm_host(arch: "arm64", family: "premium")
      vm = described_class.new(arch: "arm64", project_id: Project.generate_uuid, vm_host_id: host.id, created_at: now - 50, allocated_at: now - 40, provisioned_at: now)
      durations = nil
      expect { durations = vm.observe_provisioned("metal") }
        .to change { provision_sum("allocation", provider: "metal", arch: "arm64", family: "premium", runner: "false") }.by(a_value_within(0.001).of(10))
        .and change { provision_sum("provisioning", provider: "metal", arch: "arm64", family: "premium", runner: "false") }.by(a_value_within(0.001).of(40))
      expect(durations).to eq(duration: 40, allocation_duration: 10)
    end

    it "counts VMs in the runner service and VM pool projects as runners" do
      now = Time.now
      runner_project_id = Project.generate_uuid
      pool_project_id = Project.generate_uuid
      allow(Config).to receive_messages(github_runner_service_project_id: runner_project_id, vm_pool_project_id: pool_project_id)
      [runner_project_id, pool_project_id].each do |project_id|
        vm = described_class.new(arch: "x64", project_id:, boot_image: "ami-029bfa2717bc076d5", created_at: now - 3, allocated_at: now - 2, provisioned_at: now)
        expect { vm.observe_provisioned("aws") }.to change { provision_sum("provisioning", provider: "aws", arch: "x64", runner: "true") }.by(a_value_within(0.001).of(2))
      end
    end
  end

  describe "#load_balancer_state" do
    it "returns nil if there is no related object" do
      expect(vm.load_balancer_state).to be_nil
    end

    it "handles load balancer without vm ports" do
      project_id = Project.create(name: "test").id
      private_subnet_id = PrivateSubnet.create(name: "test", project_id:, net6: "1234::/16", net4: "10.0.0.0/8", location_id: Location::HETZNER_FSN1_ID).id
      load_balancer = LoadBalancer.create(name: "test", health_check_endpoint: "/", project_id:, private_subnet_id:)
      vm = create_vm
      LoadBalancerVm.create(vm_id: vm.id, load_balancer_id: load_balancer.id)
      expect(vm.load_balancer_state).to eq [nil, nil]

      vm.load_balancer.update(stack: LoadBalancer::Stack::IPV4)
      expect(vm.load_balancer_state).to eq [nil]
    end
  end

  describe "#display_size" do
    it "names b300 VMs of the current and the earlier per-GPU shape by their size" do
      [[28, 248], [24, 216]].product([1, 2, 4, 8]).each do |(vcpus_per_gpu, memory_gib_per_gpu), gpu_count|
        vcpus = gpu_count * vcpus_per_gpu
        vm = create_vm(vcpus:, cpu_percent_limit: vcpus * 100, memory_gib: gpu_count * memory_gib_per_gpu)
        expect(vm.display_size).to eq("b300-#{gpu_count}")
      end
    end

    it "finds the current b300 sizes by name before the earlier shapes" do
      expect(Option::VmSizes.select { it.name == "b300-8" }.map(&:vcpus)).to eq([224, 192])
      expect(Validation.validate_vm_size("b300-8", "x64").vcpus).to eq(224)
    end
  end

  describe "#cloud_hypervisor_cpu_topology" do
    it "scales a single-socket hyperthreaded system" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 6, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 4)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:2:1:1")
    end

    it "scales a dual-socket hyperthreaded system" do
      vmh = create_vm_host(total_cpus: 24, total_cores: 12, total_dies: 2, total_sockets: 2)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 4)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:2:1:1")
    end

    it "scales the b300 sizes on B300 hosts with a die per package or per CCD" do
      {
        [256, 128, 2] => {"b300-1" => "2:14:1:1", "b300-2" => "2:28:1:1", "b300-4" => "2:56:1:1", "b300-8" => "2:56:1:2"},
        [256, 128, 16] => {"b300-1" => "2:14:1:1", "b300-2" => "2:14:2:1", "b300-4" => "2:14:4:1", "b300-8" => "2:8:7:2"},
      }.each do |(total_cpus, total_cores, total_dies), topologies|
        vmh = create_vm_host(total_cpus:, total_cores:, total_dies:, total_sockets: 2)
        topologies.each do |size, topology|
          vm_size = Option::VmSizes.find { it.name == size }
          vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: vm_size.vcpus, memory_gib: vm_size.memory_gib)
          expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq(topology)
        end
      end
    end

    it "crashes if total_cpus is not multiply of total_cores" do
      vmh = create_vm_host(total_cpus: 3, total_cores: 2, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 2)
      expect { vm.cloud_hypervisor_cpu_topology }.to raise_error RuntimeError, "BUG"
    end

    it "crashes if total_dies is not a multiple of total_sockets" do
      vmh = create_vm_host(total_cpus: 24, total_cores: 12, total_dies: 3, total_sockets: 2)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 4)
      expect { vm.cloud_hypervisor_cpu_topology }.to raise_error RuntimeError, "BUG"
    end

    it "uses fewer dies when the cores do not split evenly over the dies" do
      vmh = create_vm_host(total_cpus: 32, total_cores: 16, total_dies: 2, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 30)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:15:1:1")
    end

    it "keeps the dies when the cores split evenly over the dies" do
      vmh = create_vm_host(total_cpus: 32, total_cores: 16, total_dies: 2, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 28)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:7:2:1")
    end

    it "uses fewer packages when the cores do not split evenly over the packages" do
      vmh = create_vm_host(total_cpus: 24, total_cores: 12, total_dies: 2, total_sockets: 2)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 14)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:7:1:1")
    end

    it "crashes if the vcpus is an odd number" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 6, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 5)
      expect { vm.cloud_hypervisor_cpu_topology }.to raise_error RuntimeError, "BUG: need uniform number of cores allocated per die"
    end

    it "scales a single-socket non-hyperthreaded system" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 12, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "standard", vcpus: 4)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("1:4:1:1")
    end

    it "scales a single-socket hyperthreaded system for burstable family for 2 vcpus" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 6, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 2)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("2:1:1:1")
    end

    it "scales a single-socket non-hyperthreaded system for burstable family for 2 vcpus" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 12, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 2)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("1:2:1:1")
    end

    it "scales a single-socket hyperthreaded system for burstable family for 1 vcpu" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 6, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 1)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("1:1:1:1")
    end

    it "scales a double-socket hyperthreaded system for burstable family for 1 vcpu" do
      vmh = create_vm_host(total_cpus: 24, total_cores: 12, total_dies: 2, total_sockets: 2)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 1)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("1:1:1:1")
    end

    it "scales a single-socket non-hyperthreaded system for burstable family for 1 vcpu" do
      vmh = create_vm_host(total_cpus: 12, total_cores: 12, total_dies: 1, total_sockets: 1)
      vm = create_vm(vm_host_id: vmh.id, family: "burstable", vcpus: 1)
      expect(vm.cloud_hypervisor_cpu_topology.to_s).to eq("1:1:1:1")
    end
  end

  describe "#utility functions" do
    let(:project) { Project.create(name: "test-util") }

    it "can compute the ipv4 addresses" do
      vm = create_vm(project_id: project.id)
      AssignedVmAddress.create(dst_vm_id: vm.id, ip: "1.1.1.0/32")
      expect(vm.ip4_string).to eq("1.1.1.0")
    end

    it "can compute nil if ipv4 is not assigned" do
      vm = create_vm(project_id: project.id)
      expect(vm.ip4).to be_nil
    end

    it "can compute the ipv6 addresses for non-aws location" do
      vm = create_vm(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, ephemeral_net6: "2001:db8::/64")
      expect(vm.ip6_string).to eq("2001:db8::2")

      vm.update(ephemeral_net6: nil)
      expect(vm.ip6_string).to be_nil
    end

    it "can compute the ipv6 addresses for aws location" do
      aws_location = Location.create(name: "aws-test", display_name: "AWS Test", visible: false, provider: "aws", ui_name: "aws")
      vm = create_vm(project_id: project.id, location_id: aws_location.id, ephemeral_net6: "2001:db8::/128")
      expect(vm.ip6_string).to eq("2001:db8::")

      vm.update(ephemeral_net6: nil)
      expect(vm.ip6).to be_nil
    end

    it "#provider_dispatcher_group_name returns the provider group name from location" do
      vm = create_vm(project_id: project.id)
      expect(vm.provider_dispatcher_group_name).to eq("metal")
    end

    it "returns the right private_ipv{4,6} based on the netmask" do
      ps = PrivateSubnet.create(name: "test-ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10::/64", net4: "192.168.12.0/24", project_id: project.id)
      nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "test-nic-1", ipv4_addr: "192.168.12.13").subject
      vm = create_vm(project_id: project.id, name: "vm-ipv4-test-1")
      expect(vm.private_ipv4).to be_nil
      expect(vm.private_ipv6).to be_nil
      nic.update(vm_id: vm.id)
      vm.reload
      expect(vm.private_ipv4.to_s).to eq("192.168.12.13")
      expect(vm.private_ipv6.to_s).to eq(nic.private_ipv6&.nth(2).to_s)

      ps2 = PrivateSubnet.create(name: "test-ps2", location_id: Location::HETZNER_FSN1_ID, net6: "fd11::/64", net4: "10.10.240.0/24", project_id: project.id)
      nic2 = Prog::Vnet::NicNexus.assemble(ps2.id, name: "test-nic-2", ipv4_addr: "10.10.240.1").subject
      vm2 = create_vm(project_id: project.id, name: "vm-ipv4-test-2")
      nic2.update(vm_id: vm2.id)
      expect(vm2.private_ipv4.to_s).to eq("10.10.240.1")
      expect(vm2.private_ipv6.to_s).to eq(nic2.private_ipv6&.nth(2).to_s)
    end
  end

  it "checks underlying enum value when validating" do
    vm = create_vm
    expect(vm.valid?).to be true
    def vm.display_state
      "invalid"
    end
    expect(vm.valid?).to be true
  end

  it "disallows VM ubid format as name" do
    vm = described_class.new(name: described_class.generate_ubid.to_s)
    vm.validate
    expect(vm.errors[:name]).to eq ["cannot be exactly 26 numbers/lowercase characters starting with vm to avoid overlap with id format"]
  end

  it "allows postgres server ubid format as name" do
    vm = described_class.new(name: PostgresServer.generate_ubid.to_s)
    vm.validate
    expect(vm.errors[:name]).to be_nil
  end

  it "can't share its in-host name with another VM on the same host" do
    host = create_vm_host
    create_vm(id: UBID.parse("vmp8bwtzgt5e1gj6hb7h6nwvvs").to_uuid, vm_host_id: host.id)
    create_vm(id: UBID.parse("vm1w0bmm0j6j2gh248h248h248").to_uuid, name: "other-name", vm_host_id: host.id)
    expect { create_vm(id: UBID.parse("vmp8bwtzgt5e2gfxq5tk1v58cg").to_uuid, name: "same-name", vm_host_id: host.id) }
      .to raise_error(Sequel::UniqueConstraintViolation, /vm_vm_host_id_inhost_name_uidx/)
  end

  describe "#check_pulse" do
    let(:vmh) { create_vm_host }
    let(:pulse_vm) {
      v = create_vm(vm_host_id: vmh.id)
      Strand.create_with_id(v, prog: "Vm::Nexus", label: "wait")
      v
    }

    let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate} }
    let(:pulse) { {reading: "down", reading_rpt: 5, reading_chg: Time.now - 30} }

    context "when vm is not sshable" do
      it "checks inhost_name and dnsmasq services" do
        expected_cmd = "systemctl is-active #{pulse_vm.inhost_name} #{pulse_vm.inhost_name}-dnsmasq"
        expect(session[:ssh_session]).to receive(:_exec!).with(expected_cmd).and_return("active\nactive\n")
        expect(pulse_vm.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
      end

      it "checks volume services if present" do
        vbb = create_vhost_block_backend(vm_host_id: vmh.id)
        vol = VmStorageVolume.create(vm_id: pulse_vm.id, disk_index: 0, size_gib: 10, boot: true, vhost_block_backend_id: vbb.id, vring_workers: 1)

        expected_cmd = "systemctl is-active #{pulse_vm.inhost_name} #{pulse_vm.inhost_name}-dnsmasq #{vol.vhost_backend_systemd_unit_name}"
        expect(session[:ssh_session]).to receive(:_exec!).with(expected_cmd).and_return("active\nactive\nactive\n")
        expect(pulse_vm.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
      end

      [IOError.new("closed stream"), Errno::ECONNRESET.new("recvfrom(2)")].each do |ex|
        it "reraises the exception for exception class: #{ex.class}" do
          expect(session[:ssh_session]).to receive(:_exec!).and_raise(ex)
          expect { pulse_vm.check_pulse(session:, previous_pulse: "notnil") }.to raise_error(ex)
        end
      end
    end

    context "when vm is sshable" do
      it "checks only volume services if present" do
        vbb = create_vhost_block_backend(vm_host_id: vmh.id)
        vol = VmStorageVolume.create(vm_id: pulse_vm.id, disk_index: 0, size_gib: 10, boot: true, vhost_block_backend_id: vbb.id, vring_workers: 1)

        expected_cmd = "systemctl is-active #{pulse_vm.inhost_name} #{pulse_vm.inhost_name}-dnsmasq #{vol.vhost_backend_systemd_unit_name}"
        expect(session[:ssh_session]).to receive(:_exec!).with(expected_cmd).and_return("active\nactive\nactive\n")
        expect(pulse_vm.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
      end

      it "skips volumes without vhost_block_backend" do
        VmStorageVolume.create(vm_id: pulse_vm.id, disk_index: 0, size_gib: 10, boot: true)

        expected_cmd = "systemctl is-active #{pulse_vm.inhost_name} #{pulse_vm.inhost_name}-dnsmasq"
        expect(session[:ssh_session]).to receive(:_exec!).with(expected_cmd).and_return("active\nactive\n")
        result = pulse_vm.check_pulse(session:, previous_pulse: pulse)
        expect(result[:reading]).to eq("up")
      end
    end

    it "returns down and increments checkup when a service is inactive" do
      expect(session[:ssh_session]).to receive(:_exec!).and_return("active\ninactive\n")
      result = pulse_vm.check_pulse(session:, previous_pulse: pulse)
      expect(result[:reading]).to eq("down")
      expect(pulse_vm.checkup_set?(cached: false)).to be true
    end

    it "returns down and increments checkup on SSH error" do
      expect(session[:ssh_session]).to receive(:_exec!).and_raise Sshable::SshError
      result = pulse_vm.check_pulse(session:, previous_pulse: pulse)
      expect(result[:reading]).to eq("down")
      expect(pulse_vm.checkup_set?(cached: false)).to be true
    end
  end

  it "includes init_script in params_json if set" do
    project_id = Project.create(name: "test").id
    vmh = create_vm_host(total_cpus: 12, total_cores: 12, total_dies: 1, total_sockets: 1, accepts_slices: true)
    vm = Prog::Vm::Nexus.assemble("a a", project_id).subject
    vm.update(vm_host_id: vmh.id)
    vm.vm_storage_volumes_dataset.destroy

    expect(JSON.parse(vm.params_json)["init_script"]).to eq ""
    VmInitScript.create_with_id(vm, init_script: "c")
    expect(JSON.parse(vm.reload.params_json)["init_script"]).to eq "c"
  end

  describe "#storage_volumes" do
    let(:total_cpus) { 16 }
    let(:vm_host) { create_vm_host(accepts_slices: true, total_cpus:, total_cores: 8, total_dies: 4, total_sockets: 2) }
    let(:storage_device) { StorageDevice.create(vm_host_id: vm_host.id, name: "default", available_storage_gib: 200, total_storage_gib: 200) }
    let(:boot_image) { BootImage.create(name: "boot_image", version: "1", vm_host_id: vm_host.id, activated_at: Time.now, size_gib: 1) }
    let(:kek) { StorageKeyEncryptionKey.create_random(auth_data: "auth_data") }
    let(:vbb) { create_vhost_block_backend(vm_host_id: vm_host.id) }
    let(:vm) { create_vm(vm_host_id: vm_host.id) }

    before do
      storage_device
      boot_image

      VmStorageVolume.create(
        vm_id: vm.id, disk_index: 0, size_gib: 1, boot: true,
        boot_image_id: boot_image.id, key_encryption_key_1_id: kek.id,
        storage_device_id: storage_device.id,
      )
      VmStorageVolume.create(
        vm_id: vm.id, disk_index: 1, size_gib: 100, boot: false,
        storage_device_id: storage_device.id, max_read_mbytes_per_sec: 200,
        max_write_mbytes_per_sec: 300, vhost_block_backend_id: vbb.id, vring_workers: 4,
      )

      (0..total_cpus - 1).each do |cpu|
        VmHostCpu.create(
          vm_host_id: vm_host.id,
          cpu_number: cpu,
          io: cpu < vm_host.io_cpu_count,
        )
      end
    end

    it "returns storage volumes hash list" do
      expected_device_id_0 = "#{vm.inhost_name}_0"
      expected_device_id_1 = "#{vm.inhost_name}_1"
      expect(vm.storage_volumes).to eq([
        {"boot" => true, "image" => "boot_image", "image_version" => "1", "size_gib" => 1,
         "device_id" => expected_device_id_0, "disk_index" => 0, "encrypted" => true,
         "storage_device" => "default", "read_only" => false,
         "max_read_mbytes_per_sec" => nil,
         "max_write_mbytes_per_sec" => nil,
         "vhost_block_backend_version" => nil, "num_queues" => nil, "queue_size" => 64,
         "copy_on_read" => false, "slice_name" => "system.slice", "track_written" => false},
        {"boot" => false, "image" => nil, "image_version" => nil, "size_gib" => 100,
         "device_id" => expected_device_id_1, "disk_index" => 1, "encrypted" => false,
         "storage_device" => "default", "read_only" => false,
         "max_read_mbytes_per_sec" => 200,
         "max_write_mbytes_per_sec" => 300,
         "vhost_block_backend_version" => vbb.version, "num_queues" => 4, "queue_size" => 64,
         "copy_on_read" => false, "slice_name" => "system.slice", "track_written" => false},
      ])
    end

    it "tunes ubiblk volumes of github runners for single use" do
      vm.update(location_id: Location::GITHUB_RUNNERS_ID)
      vbb.update(version: "v0.7.0")
      volumes = vm.storage_volumes
      expect(volumes[1]).to include(
        "allow_disposable_volume_optimizations" => true, "stripe_sector_count_shift" => 6,
        "seg_count_max" => 64, "seg_size_max" => 4096, "poll_timeout_us" => 100,
      )
      expect(volumes[0]).not_to have_key("allow_disposable_volume_optimizations")
    end

    it "does not tune github runner volumes on a ubiblk without the optimizations" do
      vm.update(location_id: Location::GITHUB_RUNNERS_ID)
      expect(vm.storage_volumes[1]).not_to have_key("allow_disposable_volume_optimizations")
    end

    it "does not tune volumes outside github runners" do
      vbb.update(version: "v0.7.0")
      volumes = vm.storage_volumes
      expect(volumes[1]).not_to have_key("allow_disposable_volume_optimizations")
      expect(volumes[1]).not_to have_key("stripe_sector_count_shift")
      expect(volumes[1]).not_to have_key("seg_count_max")
    end

    it "includes track_written true when set on a volume" do
      VmStorageVolume.where(vm_id: vm.id, disk_index: 1).update(track_written: true)
      volumes = vm.storage_volumes
      expect(volumes[0]["track_written"]).to be(false)
      expect(volumes[1]["track_written"]).to be(true)
    end

    it "adds archive_source when volume has machine_image_version_id" do
      project_id = Project.create(name: "test").id
      store = MachineImageStore.create(
        project_id:, location_id: Location::HETZNER_FSN1_ID,
        provider: "r2", region: "auto", endpoint: "https://r2.cloudflare.com/",
        bucket: "test-bucket", access_key: "ak", secret_key: "sk",
      )
      miv = create_machine_image_version_metal(project_id:, machine_image_store_id: store.id, store_prefix: "prefix/path")
      VmStorageVolume.where(vm_id: vm.id, disk_index: 0).update(machine_image_version_id: miv.id, boot_image_id: nil)

      volumes = vm.storage_volumes

      expect(volumes[0]).to have_key("archive_source")
      src = volumes[0]["archive_source"]
      expect(src["bucket"]).to eq("test-bucket")
      expect(src["prefix"]).to eq("prefix/path")
      expect(src["region"]).to eq("auto")
      expect(src["endpoint"]).to eq("https://r2.cloudflare.com/")
      expect(src).to have_key("encrypted_access_key_id")
      expect(src).to have_key("encrypted_secret_access_key")
      expect(src).to have_key("encrypted_archive_kek")
      expect(src["autofetch"]).to be(true)

      expect(volumes[1]).not_to have_key("archive_source")
    end

    it "boosts IO warm-up for a capped volume from a base machine image" do
      project_id = Project.create(name: "base-images").id
      allow(Config).to receive(:machine_images_service_project_id).and_return(project_id)
      miv = create_machine_image_version_metal(project_id:)
      VmStorageVolume.where(vm_id: vm.id, disk_index: 0).update(machine_image_version_id: miv.id, boot_image_id: nil, max_write_mbytes_per_sec: 200)

      expect(vm.storage_volumes[0]["boost_io_until_caught_up"]).to be(true)
    end

    it "does not boost a capped volume from a customer (non-base) machine image" do
      allow(Config).to receive(:machine_images_service_project_id).and_return(Project.create(name: "service").id)
      miv = create_machine_image_version_metal(project_id: Project.create(name: "customer").id)
      VmStorageVolume.where(vm_id: vm.id, disk_index: 0).update(machine_image_version_id: miv.id, boot_image_id: nil, max_write_mbytes_per_sec: 200)

      expect(vm.storage_volumes[0]).not_to have_key("boost_io_until_caught_up")
    end

    it "adds remote_source when volume has remote_storage_server_id" do
      source_vm = create_archive_ready_vm
      source_volume = VmStorageVolume.first(vm_id: source_vm.id)
      source_vm.vm_host.sshable.update(host: "10.0.0.9")
      rss = RemoteStorageServer.create(
        source_vm_storage_volume_id: source_volume.id,
        vm_host_id: source_vm.vm_host_id,
        psk: Base64.strict_encode64("raw-psk-bytes-0123456789abcdef"),
        psk_identity: "ubiblk-rss", port: 4600,
      )
      VmStorageVolume.where(vm_id: vm.id, disk_index: 0).update(remote_storage_server_id: rss.id, boot_image_id: nil)
      source_disk_size = 40 * 1024 * 1024 * 1024 + 8 * 1024 * 1024
      source_sshable = vm.vm_storage_volumes.find { |s| s.disk_index == 0 }.remote_storage_server.vm_host.sshable
      expect(source_sshable).to receive(:_cmd).with("sudo stat -c %s #{File.join(source_volume.path, "disk.raw")}").and_return("#{source_disk_size}\n")

      volumes = vm.storage_volumes

      expect(volumes[0]).to have_key("remote_source")
      src = volumes[0]["remote_source"]
      expect(src["address"]).to eq("10.0.0.9:4600")
      expect(src["psk_identity"]).to eq("ubiblk-rss")
      expect(src).to have_key("encrypted_psk")
      expect(src["autofetch"]).to be(true)
      expect(src["disk_size_bytes"]).to eq(source_disk_size)

      expect(volumes[1]).not_to have_key("remote_source")
    end
  end

  describe "storage IO cpu pool" do
    def pool_vm(on_slice: true)
      vmh = create_vm_host(accepts_slices: true, total_cpus: 16, total_cores: 8, total_dies: 4, total_sockets: 2)
      sd = StorageDevice.create(vm_host_id: vmh.id, name: "default", available_storage_gib: 200, total_storage_gib: 200)
      slice = (VmHostSlice.create(vm_host_id: vmh.id, name: "standard0", family: "standard", cores: 1, total_cpu_percent: 200, used_cpu_percent: 200, total_memory_gib: 8, used_memory_gib: 8) if on_slice)
      vm = create_vm(vm_host_id: vmh.id, vm_host_slice_id: slice&.id)
      # cpus 0-1 are idle IO-reserved cpus; 2-3 belong to the VM's slice
      4.times do |cpu_number|
        io = cpu_number < 2
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number:, io:, vm_host_slice_id: (slice&.id unless io))
      end
      VmStorageVolume.create(vm_id: vm.id, disk_index: 0, size_gib: 20, boot: true, storage_device_id: sd.id)
      vm
    end

    it "runs the storage service in a shared cpuset on a slice host" do
      volume = pool_vm.storage_volumes.first
      expect(volume["slice_name"]).to eq("system.slice")
      expect(volume["allowed_cpus"]).to eq([0, 1, 2, 3])
    end

    it "does not use the pool when the VM is not on a slice" do
      expect(pool_vm(on_slice: false).storage_volumes.first).not_to have_key("allowed_cpus")
    end
  end

  describe "#save_with_ephemeral_net6_error_retrying" do
    let(:project) { Project.create(name: "test") }
    let(:vm) { Prog::Vm::Nexus.assemble("a a", project.id).subject }
    let(:vm2) { Prog::Vm::Nexus.assemble("a a", project.id).subject }
    let(:vm_host) { create_vm_host(net6: "fd80:1:2::/48") }

    it "saves object if there are no exceptions raised" do
      assigned_net6 = vm_host.ip6_random_vm_network.to_s
      vm.ephemeral_net6 = assigned_net6
      expect(vm_host).not_to receive(:ip6_random_vm_network)
      vm.save_with_ephemeral_net6_error_retrying(vm_host)
      expect(vm.reload.ephemeral_net6.to_s).to eq(assigned_net6)
    end

    it "retries if there is a Sequel::ValidationFailed exception where the only error is for ephemeral_net6" do
      collision_net6 = vm_host.ip6_random_vm_network.to_s
      vm2.ephemeral_net6 = vm.ephemeral_net6 = collision_net6
      vm2.save_changes
      expect(vm_host).to receive(:ip6_random_vm_network).and_call_original
      vm.save_with_ephemeral_net6_error_retrying(vm_host)
      saved_net6 = vm.reload.ephemeral_net6
      expect(saved_net6.to_s).not_to eq(collision_net6)
      expect(vm_host.net6.rel(saved_net6)).to eq(1)  # generated address is within host's network
      expect(saved_net6.netmask.prefix_len).to eq(vm_host.net6.netmask.prefix_len + 15)  # /48 host -> /63 vm
    end

    it "raises for non-Sequel::ValidationFailed exceptions" do
      vm.ephemeral_net6 = vm_host.ip6_random_vm_network.to_s
      expect(vm_host).not_to receive(:ip6_random_vm_network)
      DB[:nic].where(vm_id: vm.id).delete
      DB[:vm_storage_volume].where(vm_id: vm.id).delete
      DB[:vm].where(id: vm.id).delete
      expect { vm.save_with_ephemeral_net6_error_retrying(vm_host) }.to raise_error(Sequel::NoExistingObject)
    end

    it "raises for Sequel::ValidationFailed exceptions for other columns" do
      vm.project_id = nil
      expect(vm_host).not_to receive(:ip6_random_vm_network)
      expect { vm.save_with_ephemeral_net6_error_retrying(vm_host) }.to raise_error(Sequel::ValidationFailed)
    end

    it "raises instead of retrying more than max_retries times" do
      vm2.ephemeral_net6 = vm.ephemeral_net6 = vm_host.ip6_random_vm_network.to_s
      vm2.save_changes
      expect(vm_host).not_to receive(:ip6_random_vm_network)
      expect { vm.save_with_ephemeral_net6_error_retrying(vm_host, max_retries: 0) }.to raise_error(Sequel::ValidationFailed)
    end
  end

  describe "#params_json" do
    let(:project) { Project.create(name: "test-params-json") }
    let(:vmh) { create_vm_host(total_cpus: 4, total_cores: 4, total_dies: 1, total_sockets: 1, accepts_slices: true) }
    let(:ps) { PrivateSubnet.create(name: "test-ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd00::/64", net4: "10.0.0.0/24", project_id: project.id) }
    let(:nic) { Prog::Vnet::NicNexus.assemble(ps.id, name: "test-nic").subject }
    let(:vm) { create_vm(project_id: project.id, vm_host_id: vmh.id, family: "standard", vcpus: 2) }
    let(:gpu_partition) { GpuPartition.create(vm_host_id: vmh.id, vm_id: vm.id, partition_id: 3, gpu_count: 1) }

    before do
      nic.update(vm_id: vm.id)
      gpu_partition
    end

    it "sets hypervisor to 'qemu' when a B200 GPU (device 2901) is present" do
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "00:00.0", device_class: "0300", vendor: "nvidia", device: "2901", numa_node: 0, iommu_group: 0)

      json = JSON.parse(vm.params_json)
      expect(json["hypervisor"]).to eq("qemu")
    end

    it "sets hypervisor to 'qemu' when a B300 GPU (device 3182) is present" do
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "00:00.0", device_class: "0300", vendor: "nvidia", device: "3182", numa_node: 0, iommu_group: 0)

      json = JSON.parse(vm.params_json)
      expect(json["hypervisor"]).to eq("qemu")
    end

    it "defaults hypervisor to 'ch' when no B200/B300 GPU is present" do
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "00:00.0", device_class: "0300", vendor: "nvidia", device: "1234", numa_node: 0, iommu_group: 0)

      json = JSON.parse(vm.params_json)
      expect(json["hypervisor"]).to eq("ch")
    end

    it "respects an explicit hypervisor argument even if a B200 GPU is present" do
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "00:00.0", device_class: "0300", vendor: "nvidia", device: "2901", numa_node: 0, iommu_group: 0)

      json = JSON.parse(vm.params_json(hypervisor: "ch"))
      expect(json["hypervisor"]).to eq("ch")
    end

    it "includes the gpu partition id" do
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "00:00.0", device_class: "0300", vendor: "nvidia", device: "2901", numa_node: 0, iommu_group: 0)

      json = JSON.parse(vm.params_json)
      expect(json["gpu_partition_id"]).to eq(3)
    end

    it "passes ConnectX-8s through only with the infiniband feature flag, with the IOMMU groups of their GPUs" do
      gpu = PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "1c:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: 104)
      PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "19:00.0", device_class: "0207", vendor: "15b3", device: "1023", numa_node: 0, iommu_group: 101, gpu_id: gpu.id)

      json = JSON.parse(vm.params_json)
      expect(json["pci_devices"]).to eq([["1c:00.0", 104]])
      expect(json["ib_devices"]).to eq([])

      project.set_ff_infiniband(true)
      json = JSON.parse(vm.reload.params_json)
      expect(json["pci_devices"]).to eq([["1c:00.0", 104]])
      expect(json["ib_devices"]).to eq([["19:00.0", 101, 104]])
    end

    it "lists the devices by slot, whatever order they are stored in" do
      project.set_ff_infiniband(true)
      [["f2:00.0", 147, "ef:00.0", 144], ["1c:00.0", 104, "19:00.0", 101], ["9d:00.0", 217, "9a:00.0", 214]].each do |gpu_slot, gpu_group, nic_slot, nic_group|
        gpu = PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: gpu_slot, device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: gpu_group)
        PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: nic_slot, device_class: "0207", vendor: "15b3", device: "1023", numa_node: 0, iommu_group: nic_group, gpu_id: gpu.id)
      end

      json = JSON.parse(vm.params_json)
      expect(json["pci_devices"]).to eq([["1c:00.0", 104], ["9d:00.0", 217], ["f2:00.0", 147]])
      expect(json["ib_devices"]).to eq([["19:00.0", 101, 104], ["9a:00.0", 214, 217], ["ef:00.0", 144, 147]])
    end

    it "does not append the serial console for non-runner vms" do
      expect(JSON.parse(vm.params_json)["append_serial_console"]).to be false
    end

    describe "NUMA nodes" do
      before do
        (0..3).each { |cpu| VmHostCpu.create(vm_host_id: vmh.id, cpu_number: cpu, io: false, numa_node: cpu % 2, core_number: cpu % 2) }
      end

      def add_gpu(slot, numa_node, iommu_group)
        PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot:, device_class: "0302", vendor: "10de", device: "3182", numa_node:, iommu_group:)
      end

      def add_slice(cpus)
        slice = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vmh, family: "standard", allowed_cpus: cpus, memory_gib: 8).subject
        vm.update(vm_host_slice_id: slice.id)
      end

      it "describes none without vnuma" do
        add_gpu("9d:00.0", 1, 217)
        expect(JSON.parse(vm.params_json)["numa_nodes"]).to eq([])
      end

      it "describes none for a vnuma vm without gpus" do
        expect(JSON.parse(vm.params_json(vnuma: true))["numa_nodes"]).to eq([])
      end

      it "describes none for a vnuma vm with only some of the gpus of the host" do
        add_gpu("9d:00.0", 1, 217)
        PciDevice.create(vm_host_id: vmh.id, slot: "1c:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: 104)
        expect(JSON.parse(vm.params_json(vnuma: true))["numa_nodes"]).to eq([])
      end

      it "describes a NUMA node for each socket, with an even share of the memory, the cpus of each core together and its gpus, without the other devices" do
        gpu = add_gpu("9d:00.0", 1, 217)
        add_gpu("1c:00.0", 0, 104)
        PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "9a:00.0", device_class: "0207", vendor: "15b3", device: "1023", numa_node: 1, iommu_group: 214, gpu_id: gpu.id)
        PciDevice.create(vm_host_id: vmh.id, vm_id: vm.id, slot: "9d:00.1", device_class: "0403", vendor: "10de", device: "22e8", numa_node: nil, iommu_group: 217)
        add_slice([0, 1, 2, 3])
        expect(vm).to receive(:cloud_hypervisor_cpu_topology).and_return(Vm::CloudHypervisorCpuTopo.new(2, 1, 1, 2))
        expect(JSON.parse(vm.params_json(vnuma: true))["numa_nodes"]).to eq([
          {"host_node" => 0, "mem_gib" => 4, "cpus" => [0, 2], "pci_devices" => ["1c:00.0"]},
          {"host_node" => 1, "mem_gib" => 4, "cpus" => [1, 3], "pci_devices" => ["9d:00.0"]},
        ])
      end

      it "fails if the NUMA nodes don't match the sockets" do
        add_gpu("9d:00.0", 1, 217)
        add_gpu("1c:00.0", 0, 104)
        expect { vm.params_json(vnuma: true) }.to raise_error RuntimeError, "BUG: 2 NUMA nodes for 1 sockets"
      end

      it "fails without a slice" do
        add_gpu("9d:00.0", 1, 217)
        expect { vm.params_json(vnuma: true) }.to raise_error RuntimeError, "BUG: guest NUMA nodes need a slice"
      end

      it "fails on cloud hypervisor" do
        add_gpu("9d:00.0", 1, 217)
        add_slice([0, 1])
        expect { vm.params_json(vnuma: true, hypervisor: "ch") }.to raise_error RuntimeError, "BUG: guest NUMA nodes need QEMU"
      end

      it "fails if the cpus of the slice on a NUMA node don't match the vCPUs of its socket" do
        add_gpu("9d:00.0", 1, 217)
        add_slice([1])
        expect { vm.params_json(vnuma: true) }.to raise_error RuntimeError, "BUG: 1 cpus on NUMA node 1 for 2 vCPUs"
      end
    end

    it "passes whether the vm gets the runner metrics disk" do
      expect(JSON.parse(vm.params_json(runner_metrics: true))["runner_metrics"]).to be true
    end

    it "appends the serial console for github runner vms" do
      vm.update(location_id: Location::GITHUB_RUNNERS_ID)
      expect(JSON.parse(vm.params_json)["append_serial_console"]).to be true
    end

    it "disables ipv6 for vms on a host with ipv6 disabled" do
      vmh.update(ipv6_disabled: true)
      expect(JSON.parse(vm.params_json)["ipv6_disabled"]).to be true
    end
  end

  describe "#private_ipv4_string" do
    it "includes the private IPv4 address as a string" do
      vm.define_singleton_method(:private_ipv4) { NetAddr.parse_ip("1.1.1.0") }
      expect(vm.private_ipv4_string).to eq "1.1.1.0"
    end
  end

  describe "#private_ipv6_string" do
    it "includes the private IPv6 address as a string" do
      vm.define_singleton_method(:private_ipv6) { NetAddr.parse_ip("::2") }
      expect(vm.private_ipv6_string).to eq "::2"
    end
  end

  describe "#create_storage_volumes" do
    it "creates storage volumes" do
      vm = create_vm
      params = [
        {boot: true, size_gib: 10, disk_index: 0},
        {boot: false, size_gib: 20, disk_index: 1},
      ]
      vm.create_storage_volumes(params)
      expect(vm.vm_storage_volumes_dataset.count).to eq(2)
      vol1 = vm.vm_storage_volumes_dataset.first(disk_index: 0)
      expect(vol1.boot).to be true
      expect(vol1.size_gib).to eq(10)
      vol2 = vm.vm_storage_volumes_dataset.first(disk_index: 1)
      expect(vol2.boot).to be false
      expect(vol2.size_gib).to eq(20)
    end

    it "creates storage volumes with machine image if specified" do
      miv = create_machine_image_version_metal
      vm = create_vm
      params = [
        {boot: true, size_gib: 10, disk_index: 0, machine_image_version_id: miv.id},
      ]
      vm.create_storage_volumes(params)
      expect(vm.vm_storage_volumes_dataset.count).to eq(1)
      vol = vm.vm_storage_volumes_dataset.first
      expect(vol.boot).to be true
      expect(vol.size_gib).to eq(10)
      expect(vol.machine_image_version_id).to eq(miv.id)
    end

    it "fails if machine image version is specified but not found" do
      miv = create_machine_image_version_metal
      miv_id = miv.id
      vm = create_vm
      params = [
        {boot: true, size_gib: 10, disk_index: 0, machine_image_version_id: miv_id},
      ]
      miv.destroy
      expect { vm.create_storage_volumes(params) }.to raise_error(RuntimeError, "machine image version #{miv_id} is not available")
    end

    it "fails if machine image version is specified but is destroying" do
      miv = create_machine_image_version_metal
      vm = create_vm
      params = [
        {boot: true, size_gib: 10, disk_index: 0, machine_image_version_id: miv.id},
      ]
      miv.update(status: "destroying")
      expect { vm.create_storage_volumes(params) }.to raise_error(RuntimeError, "machine image version #{miv.id} is not available")
    end

    it "fails if machine image version is specified but still being created" do
      miv = create_machine_image_version_metal
      vm = create_vm
      params = [
        {boot: true, size_gib: 10, disk_index: 0, machine_image_version_id: miv.id},
      ]
      miv.update(status: "creating", archive_size_mib: nil)
      expect { vm.create_storage_volumes(params) }.to raise_error(RuntimeError, "machine image version #{miv.id} is not available")
    end
  end

  describe "maintenance window" do
    let(:vm) { create_vm }

    it "validates maintenance_window_start_at" do
      expect { vm.update(maintenance_window_start_at: 24) }.to raise_error(Sequel::ValidationFailed, /maintenance_window_start_at must be between 0 and 23/)
      expect { vm.update(maintenance_window_start_at: -1) }.to raise_error(Sequel::ValidationFailed, /maintenance_window_start_at must be between 0 and 23/)
      expect { vm.update(maintenance_window_start_at: 9) }.not_to raise_error
    end

    it "returns in_maintenance_window? correctly" do
      vm.update(maintenance_window_start_at: nil)
      expect(vm.in_maintenance_window?).to be(true)

      vm.update(maintenance_window_start_at: 1)
      expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 2), Time.utc(2025, 5, 1, 4), Time.utc(2025, 5, 1, 0))
      expect(vm.in_maintenance_window?).to be(true)
      expect(vm.in_maintenance_window?).to be(false)
      expect(vm.in_maintenance_window?).to be(false)
    end
  end
end

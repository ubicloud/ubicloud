# frozen_string_literal: true

require_relative "../model/spec_helper"
require "netaddr"

Al = Scheduling::Allocator
TestAllocation = Struct.new(:score, :is_valid)
TestResourceAllocation = Struct.new(:utilization, :is_valid)
RSpec.describe Scheduling::Allocator do
  let(:vm) {
    Vm.new(family: "standard", vcpus: 2, cpu_percent_limit: 200, cpu_burst_percent_limit: 0, memory_gib: 8, name: "dummy-vm", arch: "x64", location_id: Location::HETZNER_FSN1_ID, ip4_enabled: "true", created_at: Time.now, unix_user: "", public_key: "", boot_image: "ubuntu-jammy").tap {
      it.id = "2464de61-7501-8374-9ab0-416caebe31da"
    }
  }

  # Creates a Request object with the given parameters
  #
  def create_req(vm, storage_volumes, target_host_utilization: 0.55, distinct_storage_devices: false, gpu_count: 0, gpu_device: nil, allocation_state_filter: ["accepting"], host_filter: [], host_exclusion_filter: [], data_center_exclusion_filter: [], location_filter: [], location_preference: [], use_slices: true, require_shared_slice: false, diagnostics: false, family_filter: [], minimum_vhost_block_backend_version: nil, os_filter: nil, project_id: nil)
    Al::Request.new(
      vm.id,
      vm.vcpus,
      vm.memory_gib,
      storage_volumes.map { it["size_gib"] }.sum,
      storage_volumes.size.times.zip(storage_volumes).to_h.sort_by { |k, v| v["size_gib"] * -1 },
      vm.boot_image,
      distinct_storage_devices,
      gpu_count,
      gpu_device,
      true,
      target_host_utilization,
      vm.arch,
      allocation_state_filter,
      host_filter,
      host_exclusion_filter,
      data_center_exclusion_filter,
      location_filter,
      location_preference,
      vm.family,
      vm.cpu_percent_limit,
      use_slices,
      require_shared_slice,
      diagnostics,
      family_filter,
      minimum_vhost_block_backend_version,
      os_filter,
      project_id,
    )
  end

  def create_storage_volumes(vm, storage_volume_params)
    vm.create_storage_volumes(storage_volume_params.map { it.transform_keys(&:to_sym) })
  end

  describe "allocation_request" do
    let(:storage_volumes) {
      [{
        "use_bdev_ubi" => false,
        "size_gib" => 11,
        "boot" => true,
      }, {
        "use_bdev_ubi" => true,
        "size_gib" => 22,
        "boot" => false,
      }]
    }

    let(:project) { Project.create(name: "test-project") }
    let(:vm) {
      vm = Vm.create(
        project_id: project.id, family: "standard", cores: 0, vcpus: 2, cpu_percent_limit: 200,
        cpu_burst_percent_limit: 0, memory_gib: 8, name: "dummy-vm", arch: "x64",
        location_id: Location::HETZNER_FSN1_ID, ip4_enabled: true, created_at: Time.now,
        unix_user: "ubi", public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINYf51IA6bHApuggkz/VksM1cZ0elj2gNQQfPBFdlpRW",
        boot_image: "ubuntu-jammy",
      )
      create_storage_volumes(vm, storage_volumes)
      vm
    }

    it "fails if no valid allocation is found" do
      expect(Al::Allocation).to receive(:ranked_allocations).and_return([])
      expect { described_class.allocate(vm, storage_volumes) }.to raise_error Scheduling::Allocator::NoSpaceLeft, "Vm[\"#{vm.ubid}\"] no space left on any eligible host"
    end

    it "allocates on the next candidate if the better ones are busy" do
      busy = instance_double(Al::Allocation, allocate: nil)
      free = instance_double(Al::Allocation, to_s: "free allocation")
      expect(free).to receive(:allocate).with(vm).and_return(free)
      expect(Al::Allocation).to receive(:ranked_allocations).and_return([busy, busy, free])
      expect(Clog).to receive(:emit).with("vm allocated", hash_including(allocation: "free allocation", skipped_hosts: 2))
      described_class.allocate(vm, storage_volumes)
    end

    it "fails if the best candidates are busy" do
      busy = instance_double(Al::Allocation)
      expect(busy).to receive(:allocate).with(vm).and_return(nil).twice
      expect(Al::Allocation).to receive(:ranked_allocations).and_return([busy, busy])
      expect { described_class.allocate(vm, storage_volumes) }.to raise_error Scheduling::Allocator::HostsBusy, "Vm[\"#{vm.ubid}\"] the best eligible hosts are busy"
    end

    it "persists valid allocation" do
      vmh = create_vm_host(total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses

      described_class.allocate(vm, storage_volumes)
      expect(vm.reload.vm_host_id).to eq(vmh.id)
      expect(vm.vm_storage_volumes.count).to eq(2)
    end

    describe "with keep_ip4" do
      let(:vm_hosts) {
        Array.new(2) do
          vmh = create_vm_host(total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
          BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
          StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
          SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
          vmh
        end
      }

      before do
        address = Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vm_hosts[0].id)
        address.populate_ipv4_addresses
        other_vm = create_vm
        3.times { |i| AssignedVmAddress.create(dst_vm_id: other_vm.id, ip: address.cidr.nth(i).to_s, address_id: address.id) }
        AssignedVmAddress.create(dst_vm_id: vm.id, ip: "1.1.1.3", address_id: address.id)
        Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vm_hosts[1].id).populate_ipv4_addresses
        Sshable.create_with_id(vm)
      end

      it "keeps the ip4 address that is assigned before the allocation" do
        described_class.allocate(vm, storage_volumes, host_filter: [vm_hosts[0].id], keep_ip4: true)
        expect(vm.reload.vm_host_id).to eq(vm_hosts[0].id)
        expect(AssignedVmAddress.where(dst_vm_id: vm.id).select_map(:ip).map(&:to_s)).to eq(["1.1.1.3/32"])
        expect(vm.sshable.host).to eq("1.1.1.3")
      end

      it "fails if the ip4 address is not routed to the forced host" do
        expect { described_class.allocate(vm, storage_volumes, host_filter: [vm_hosts[1].id], keep_ip4: true) }
          .to raise_error RuntimeError, "Vm[\"#{vm.ubid}\"] assigned ip4 address is not routed to the forced host"
        expect(vm.reload.vm_host_id).to be_nil
      end

      it "fails if no host is forced" do
        expect { described_class.allocate(vm, storage_volumes, keep_ip4: true) }
          .to raise_error RuntimeError, "Vm[\"#{vm.ubid}\"] assigned ip4 address is not routed to the forced host"
      end
    end

    it "handles non-existing family" do
      vm.family = "non-existing-family"
      expect { described_class.allocate(vm, storage_volumes) }.to raise_error Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/
    end

    it "uses premium host target utilization if it's enabled" do
      vmh = create_vm_host(family: "premium", total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses

      described_class.allocate(vm, storage_volumes, family_filter: ["premium", "standard"])
      expect(vm.reload.vm_host_id).to eq(vmh.id)
    end

    it "prefers the host with the lower additional score among otherwise equal hosts" do
      plain = create_vm_host(total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      preferred = create_vm_host(total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2, score_offset: -1)
      [[plain, "1.1.1.0/30"], [preferred, "2.1.1.0/30"]].each do |vmh, cidr|
        BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
        StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
        SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
        Address.create(cidr:, routed_to_host_id: vmh.id).populate_ipv4_addresses
      end
      expect(Al::Allocation).to receive(:random_score).and_return(0).at_least(:once)

      described_class.allocate(vm, storage_volumes)
      expect(vm.reload.vm_host_id).to eq(preferred.id)
    end
  end

  describe "candidate_selection" do
    let(:req) {
      Al::Request.new(
        "2464de61-7501-8374-9ab0-416caebe31da", 4, 8, 33,
        [[1, {"use_bdev_ubi" => true, "size_gib" => 22, "boot" => false}],
          [0, {"use_bdev_ubi" => false, "size_gib" => 11, "boot" => true}]],
        "ubuntu-jammy", false, 0, nil, true, 0.65, "x64", ["accepting"], [], [], [], [], [],
        "standard", 400, true, false, false, [],
      )
    }

    it "prints diagnostics if flagged" do
      expect(req).to receive(:diagnostics).and_return(true).at_least(:once)
      expect(Clog).to receive(:emit).with("Allocator query for vm", instance_of(Hash)) do |_, b|
        expect(b[:allocator_query].keys).to eq([:vm_id, :sql, :counts])
        expect(b[:allocator_query][:counts]).to eq [[:base, 0]]
      end
      Al::Allocation.ranked_allocations(req).first
    end

    it "selects the best allocation candidates, up to the maximum host attempts" do
      candidates = [[0.1, false], [5, true], [0.9, true], [99, true]]
      candidates.each { expect(Al::Allocation).to receive(:new).once.ordered.with(it, req).and_return TestAllocation.new(it[0], it[1]) }
      expect(Al::Allocation).to receive(:candidate_hosts).with(req).and_return(candidates)
      expect(Al::Allocation).to receive(:random_score).and_return(0).at_least(:once)
      expect(Config).to receive(:allocator_max_host_attempts).and_return(2)

      expect(Al::Allocation.ranked_allocations(req)).to eq([TestAllocation.new(0.9, true), TestAllocation.new(5, true)])
    end

    it "disqualifies invalid candidates" do
      vmh1 = create_vm_host(allocation_state: "accepting", arch: "x64", location_id: Location::HETZNER_FSN1_ID, total_cores: 7, used_cores: 6, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(allocation_state: "draining", arch: "x64", location_id: Location::HETZNER_FSN1_ID, total_cores: 8, used_cores: 1, total_hugepages_1g: 8, used_hugepages_1g: 2)
      vmh3 = create_vm_host(allocation_state: "accepting", arch: "arm64", location_id: Location::HETZNER_FSN1_ID, total_cores: 8, used_cores: 0, total_hugepages_1g: 8, used_hugepages_1g: 0)
      vmh4 = create_vm_host(allocation_state: "accepting", arch: "x64", location_id: Location::HETZNER_FSN1_ID, total_cores: 8, used_cores: 6, total_hugepages_1g: 8, used_hugepages_1g: 5)
      vmh5 = create_vm_host(allocation_state: "accepting", arch: "x64", location_id: "6b9ef786-b842-8420-8c65-c25e3d4bdf3d", total_cores: 8, used_cores: 6, total_hugepages_1g: 80, used_hugepages_1g: 5)

      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh3.id, name: "stor1", available_storage_gib: 20, total_storage_gib: 30)
      StorageDevice.create(vm_host_id: vmh3.id, name: "stor2", available_storage_gib: 20, total_storage_gib: 30)
      StorageDevice.create(vm_host_id: vmh4.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh5.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100, enabled: false)

      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      Address.create(cidr: "3.1.1.0/30", routed_to_host_id: vmh3.id).populate_ipv4_addresses
      Address.create(cidr: "4.1.1.0/30", routed_to_host_id: vmh4.id).populate_ipv4_addresses
      Address.create(cidr: "5.1.1.0/30", routed_to_host_id: vmh5.id).populate_ipv4_addresses

      expect(Clog).to receive(:emit).twice.with("Allocator query for vm", instance_of(Hash)) do |_, b|
        expect(b[:allocator_query][:counts]).to eq [[:base, 3], [:space, 1], [:boot_image, 0]]
      end
      Al::Allocation.ranked_allocations(req).first
      expect(Al::Allocation.candidate_hosts(req)).to eq([])

      req.boot_image = "github-ubuntu-2404"
      expect(Clog).not_to receive(:emit)
      expect(Al::Allocation.candidate_hosts(req)).to eq([])
    end

    it "retrieves correct values" do
      vmh = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 3, total_hugepages_1g: 10, used_hugepages_1g: 2)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      sd1 = StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 123, total_storage_gib: 345)
      sd2 = StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 12, total_storage_gib: 99)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      VmHostInventory.create(server_model: "AX102") { it.id = vmh.id }

      expect(Al::Allocation.candidate_hosts(req))
        .to eq([{location_id: vmh.location_id,
                 num_storage_devices: 2,
                 storage_devices: [{"available_storage_gib" => sd2.available_storage_gib, "id" => sd2.id, "total_storage_gib" => sd2.total_storage_gib},
                   {"available_storage_gib" => sd1.available_storage_gib, "id" => sd1.id, "total_storage_gib" => sd1.total_storage_gib}],
                 total_cpus: vmh.total_cpus,
                 total_cores: vmh.total_cores,
                 total_hugepages_1g: vmh.total_hugepages_1g,
                 total_storage_gib: sd1.total_storage_gib + sd2.total_storage_gib,
                 available_storage_gib: sd1.available_storage_gib + sd2.available_storage_gib,
                 used_cores: vmh.used_cores,
                 used_hugepages_1g: vmh.used_hugepages_1g,
                 vm_host_id: vmh.id,
                 ipv4_available: true,
                 num_gpus: 0,
                 use_gpu_partition: false,
                 available_gpus: 0,
                 available_iommu_groups: nil,
                 vm_provisioning_count: 0,
                 accepts_slices: false,
                 family: "standard",
                 score_offset: 0.0,
                 server_model: "AX102"}])
    end

    it "retrieves owned hosts only for their project, and unowned hosts only outside dedicated locations, unless the host is forced" do
      project_id = Project.create(name: "owner").id
      shared, owned = Array.new(2) do |i|
        vmh = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2, project_id: (project_id if i == 1))
        StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
        Address.create(cidr: "#{i + 1}.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
        BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
        vmh
      end

      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([shared.id])
      req.project_id = Project.create(name: "other").id
      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([shared.id])
      req.host_filter = [owned.id]
      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([owned.id])
      req.host_filter = []
      req.project_id = project_id
      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to contain_exactly(shared.id, owned.id)

      Location.where(id: shared.location_id).update(dedicated: true)
      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([owned.id])
    end

    it "does not filter out storage devices with >= threshold available for a small request" do
      large = Config.allocator_large_storage_device_gib
      vmh = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 3, total_hugepages_1g: 10, used_hugepages_1g: 2)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      StorageDevice.create(vm_host_id: vmh.id, name: "big", available_storage_gib: large, total_storage_gib: large)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      req.location_filter = [Location::HETZNER_FSN1_ID]

      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([vmh.id])
    end

    it "retrieves provisioning count" do
      vmh = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 3, total_hugepages_1g: 10, used_hugepages_1g: 2)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      sd1 = StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 123, total_storage_gib: 345)
      create_vm(vm_host_id: vmh.id, location_id: vmh.location_id, boot_image: "", display_state: "creating")
      create_vm(vm_host_id: vmh.id, location_id: vmh.location_id, boot_image: "ubuntu-jammy", display_state: "creating")
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)

      expect(req).to receive(:diagnostics).and_return(true).at_least(:once)
      expect(Clog).to receive(:emit).with("Allocator query for vm", instance_of(Hash)) do |_, b|
        expect(b[:allocator_query][:counts]).to eq [[:base, 1], [:space, 1], [:boot_image, 1], [:ipv4, 1], [:owner, 1], [:allocation_state, 1], [:non_gpu, 1]]
      end
      expect(Al::Allocation.candidate_hosts(req))
        .to eq([{location_id: vmh.location_id,
                 num_storage_devices: 1,
                 storage_devices: [{"available_storage_gib" => sd1.available_storage_gib, "id" => sd1.id, "total_storage_gib" => sd1.total_storage_gib}],
                 total_cpus: vmh.total_cpus,
                 total_cores: vmh.total_cores,
                 total_hugepages_1g: vmh.total_hugepages_1g,
                 total_storage_gib: sd1.total_storage_gib,
                 available_storage_gib: sd1.available_storage_gib,
                 used_cores: vmh.used_cores,
                 used_hugepages_1g: vmh.used_hugepages_1g,
                 vm_host_id: vmh.id,
                 ipv4_available: true,
                 num_gpus: 0,
                 available_gpus: 0,
                 use_gpu_partition: false,
                 available_iommu_groups: nil,
                 vm_provisioning_count: 2,
                 accepts_slices: false,
                 family: "standard",
                 score_offset: 0.0,
                 server_model: nil}])
    end

    it "applies host filter" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.host_filter = [vmh2.id]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
    end

    it "applies host exclusion filter" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.host_exclusion_filter = [vmh1.id]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
    end

    it "applies data center exclusion filter" do
      vmh1 = create_vm_host(data_center: "dc1", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(data_center: "dc2", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.data_center_exclusion_filter = ["dc1"]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
    end

    it "applies location filter" do
      vmh1 = create_vm_host(location_id: Location::HETZNER_FSN1_ID, total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(location_id: "6b9ef786-b842-8420-8c65-c25e3d4bdf3d", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.location_filter = [Location::HETZNER_FSN1_ID]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh1.id)
    end

    it "applies family filter" do
      vmh1 = create_vm_host(family: "premium", total_cpus: 10, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(family: "standard", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.family_filter = ["premium"]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh1.id)
    end

    it "applies os filter" do
      vmh1 = create_vm_host(os_version: "ubuntu-24.04", total_cpus: 10, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(os_version: "ubuntu-22.04", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.os_filter = "ubuntu-24.04"
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.map { it[:vm_host_id] }).to eq([vmh1.id])

      vmh3 = create_vm_host(os_version: "ubuntu-26.04", total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh3.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "3.1.1.0/30", routed_to_host_id: vmh3.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh3.id, activated_at: Time.now, size_gib: 3)

      req.os_filter = ["ubuntu-24.04", "ubuntu-26.04"]
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.map { it[:vm_host_id] }).to contain_exactly(vmh1.id, vmh3.id)
    end

    it "filters hosts by minimum vhost block backend version" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)
      create_vhost_block_backend(version: "v0.4.0", vm_host_id: vmh1.id, allocation_weight: 100)
      create_vhost_block_backend(version: "v0.3.0", vm_host_id: vmh2.id, allocation_weight: 100)
      create_vhost_block_backend(version: "v0.1.7", vm_host_id: vmh2.id, allocation_weight: 100)

      req.minimum_vhost_block_backend_version = 400
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh1.id)
    end

    it "excludes hosts with zero-weight vhost block backend even if version matches" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      create_vhost_block_backend(version: "v0.4.0", vm_host_id: vmh1.id, allocation_weight: 0)

      req.minimum_vhost_block_backend_version = 400
      cand = Al::Allocation.candidate_hosts(req)

      expect(cand).to be_empty
    end

    it "does not filter by vhost block backend version when not requested" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)

      cand = Al::Allocation.candidate_hosts(req)

      expect(cand.size).to eq(1)
    end

    it "retrieves candidates with enough storage devices" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor2", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.distinct_storage_devices = true
      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
    end

    it "retrieves candidates with available ipv4 addresses if ip4_enabled" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      address = Address.create(cidr: "2.1.1.0/32", routed_to_host_id: vmh2.id).tap(&:populate_ipv4_addresses)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(2)

      vm.update(project_id: Project.create(name: "test").id, public_key: "a a", cores: 1)
      AssignedVmAddress.create(dst_vm_id: vm.id, address_id: address.id, ip: "2.1.1.0")
      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh1.id)
    end

    it "retrieves candidates without available ipv4 addresses if not ip4_enabled" do
      req.needs_ip4_allocation = false
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/32", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(2)
    end

    it "retrieves candidates with no ipv4 addresses at all if not ip4_enabled" do
      req.needs_ip4_allocation = false
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)

      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh1.id)
    end

    it "retrieves candidates with gpu if gpu_count > 0" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vmh2.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh2.id, slot: "02:00.0", device_class: "0300", vendor: "vd", device: "dv2", numa_node: 0, iommu_group: 9)
      PciDevice.create(vm_host_id: vmh2.id, slot: "03:00.0", device_class: "1234", vendor: "vd", device: "dv3", numa_node: 0, iommu_group: 11)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.gpu_count = 1
      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
      expect(cand.first[:available_iommu_groups].map(&:to_h)).to contain_exactly(
        a_hash_including("iommu_group" => 3, "numa_node" => 0),
        a_hash_including("iommu_group" => 9, "numa_node" => 0),
      )
    end

    it "retrieves candidates with gpu if gpu_count is zero but host is forced" do
      vmh1 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      vmh2 = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh1.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh1.id).populate_ipv4_addresses
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vmh2.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh2.id, slot: "02:00.0", device_class: "0300", vendor: "vd", device: "dv2", numa_node: 0, iommu_group: 9)
      PciDevice.create(vm_host_id: vmh2.id, slot: "03:00.0", device_class: "1234", vendor: "vd", device: "dv3", numa_node: 0, iommu_group: 11)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh1.id, activated_at: Time.now, size_gib: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)

      req.host_filter = [vmh2.id]
      cand = Al::Allocation.candidate_hosts(req)
      expect(cand.size).to eq(1)
      expect(cand.first[:vm_host_id]).to eq(vmh2.id)
      expect(cand.first[:available_iommu_groups].map(&:to_h)).to contain_exactly(
        a_hash_including("iommu_group" => 3, "numa_node" => 0),
        a_hash_including("iommu_group" => 9, "numa_node" => 0),
      )
    end

    it "retrieves candidates with gpu if gpu_count is zero but host is in a ubicloud provided location" do
      loc = Location.first(provider: "ubicloud")
      vmh = create_vm_host(location_id: loc.id, total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      req.location_filter = [loc.id]
      cand = Al::Allocation.candidate_hosts(req)
      expect(req).to be_single_ubicloud_location
      expect(cand.size).to eq(1)
    end

    it "retrieves for a vnuma vm with gpus only hosts of its project" do
      project_id = Project.create(name: "owner").id
      hosts = [project_id, nil].map.with_index do |owner, i|
        vmh = create_vm_host(total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2, project_id: owner)
        StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
        Address.create(cidr: "#{i + 1}.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
        BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
        PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: 3)
        vmh
      end
      req.gpu_count = 1
      req.project_id = project_id

      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to match_array(hosts.map(&:id))
      req.vnuma = true
      expect(Al::Allocation.candidate_hosts(req).map { it[:vm_host_id] }).to eq([hosts.first.id])
    end

    it "excludes hosts with gpu for a vnuma vm without gpus, even in a ubicloud provided location" do
      loc = Location.first(provider: "ubicloud")
      vmh = create_vm_host(location_id: loc.id, total_cpus: 14, total_cores: 7, used_cores: 4, total_hugepages_1g: 10, used_hugepages_1g: 2)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      req.location_filter = [loc.id]
      req.vnuma = true
      expect(Al::Allocation.candidate_hosts(req)).to be_empty
    end
  end

  describe "Allocation" do
    let(:req) {
      Al::Request.new(
        "2464de61-7501-8374-9ab0-416caebe31da", 4, 16, 33,
        [[1, {"use_bdev_ubi" => true, "size_gib" => 22, "boot" => false}],
          [0, {"use_bdev_ubi" => false, "size_gib" => 11, "boot" => true}]],
        "ubuntu-jammy", false, 0, nil, true, 0.65, "x64", ["accepting"], [], [], [], [], [],
        "standard", 400,
      )
    }
    let(:vmhds) {
      {location_id: Location::HETZNER_FSN1_ID,
       num_storage_devices: 2,
       storage_devices: [{"available_storage_gib" => 10, "id" => "sd1id", "total_storage_gib" => 10},
         {"available_storage_gib" => 101, "id" => "sd2id", "total_storage_gib" => 91}],
       total_storage_gib: 111,
       available_storage_gib: 101,
       total_cpus: 16,
       total_cores: 8,
       used_cores: 3,
       total_hugepages_1g: 32,
       used_hugepages_1g: 9,
       num_gpus: 0,
       available_gpus: 0,
       vm_host_id: "15e11815-3d4f-8771-9cac-ce4cdcbda5c1",
       vm_provisioning_count: 0,
       score_offset: 0}
    }

    it "initializes individual resource allocations" do
      allocation = Al::Allocation.new(vmhds, req)
      expect(allocation.is_valid).to be_truthy
    end

    it "is valid only if all resource allocations are valid" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, false))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))

      allocation = Al::Allocation.new(vmhds, req)
      expect(allocation.score).to eq 0
      expect(allocation.is_valid).to be_falsy
    end

    it "has score of 0 if all resources are at target utilization" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))

      expect(Al::Allocation.new(vmhds, req).score).to eq 0
    end

    it "is penalized if utilization is below target" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 0.9, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 0.9, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 0.9, true))
      expect(Al::Allocation.new(vmhds, req).score).to be > 0
    end

    it "penalizes over-utilization more than under-utilization" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      score_low_utilization = Al::Allocation.new(vmhds, req).score

      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 1.01, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 1.01, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization * 1.01, true))
      score_over_target = Al::Allocation.new(vmhds, req).score

      expect(score_over_target).to be > score_low_utilization
    end

    it "penalizes imbalance" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.5, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.5, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.5, true))
      score_balance = Al::Allocation.new(vmhds, req).score

      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.4, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.5, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(0.6, true))
      score_imbalance = Al::Allocation.new(vmhds, req).score

      expect(score_imbalance).to be > score_balance
    end

    it "penalizes non-gpu vms on hosts with gpu" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      vmhds[:location_id] = "6b9ef786-b842-8420-8c65-c25e3d4bdf3d"
      vmhds[:num_gpus] = 1
      req.host_filter = ["15e11815-3d4f-8771-9cac-ce4cdcbda5c1"]
      expect(Al::Allocation.new(vmhds, req).score).to eq(5.0)
    end

    it "penalizes breaking up a large storage device in a protected location" do
      large = Config.allocator_large_storage_device_gib
      vmhds[:location_id] = Config.allocator_protected_large_storage_location_ids.first
      vmhds[:storage_devices] = [{"available_storage_gib" => 10, "id" => "sd1id", "total_storage_gib" => 10},
        {"available_storage_gib" => large, "id" => "sd2id", "total_storage_gib" => large}]
      vmhds[:available_storage_gib] = large + 10
      vmhds[:total_storage_gib] = large + 10

      score_protected = Al::Allocation.new(vmhds, req).score

      vmhds[:location_id] = Location::HETZNER_HEL1_ID
      score_unprotected = Al::Allocation.new(vmhds, req).score

      expect(score_protected - score_unprotected).to be_within(0.0001).of(5)
    end

    it "does not penalize an allocation that keeps the large storage device's whole multiples intact" do
      large = Config.allocator_large_storage_device_gib
      vmhds[:location_id] = Config.allocator_protected_large_storage_location_ids.first
      vmhds[:storage_devices] = [{"available_storage_gib" => 2 * large + 100, "id" => "sd1id", "total_storage_gib" => 2 * large + 100}]
      vmhds[:available_storage_gib] = 2 * large + 100
      vmhds[:total_storage_gib] = 2 * large + 100

      score_protected = Al::Allocation.new(vmhds, req).score

      vmhds[:location_id] = Location::HETZNER_HEL1_ID
      expect(score_protected).to be_within(0.0001).of(Al::Allocation.new(vmhds, req).score)
    end

    it "does not penalize a request that needs a large storage device" do
      large = Config.allocator_large_storage_device_gib
      vmhds[:location_id] = Config.allocator_protected_large_storage_location_ids.first
      vmhds[:storage_devices] = [{"available_storage_gib" => 2 * large, "id" => "sd1id", "total_storage_gib" => 2 * large}]
      vmhds[:available_storage_gib] = 2 * large
      vmhds[:total_storage_gib] = 2 * large
      req.storage_gib = large
      req.storage_volumes = [[0, {"use_bdev_ubi" => false, "size_gib" => large, "boot" => true}]]

      score_protected = Al::Allocation.new(vmhds, req).score

      vmhds[:location_id] = Location::HETZNER_HEL1_ID
      expect(score_protected).to be_within(0.0001).of(Al::Allocation.new(vmhds, req).score)
    end

    it "penalizes concurrent provisioning for github runners" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      vmhds[:location_id] = "6b9ef786-b842-8420-8c65-c25e3d4bdf3d"
      vmhds[:vm_provisioning_count] = 1
      expect(Al::Allocation.new(vmhds, req).score).to eq(0.5)
    end

    it "penalizes AX161 github runners" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      vmhds[:location_id] = "6b9ef786-b842-8420-8c65-c25e3d4bdf3d"
      vmhds[:total_cores] = 32
      vmhds[:total_cpus] = 64
      expect(Al::Allocation.new(vmhds, req).score).to eq(0.5)
    end

    it "adds the host's additional score" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      vmhds[:score_offset] = -0.7
      expect(Al::Allocation.new(vmhds, req).score).to eq(-0.7)
    end

    it "prioritize AX102 github runners for premium CPU testers" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      vmhds[:location_id] = "6b9ef786-b842-8420-8c65-c25e3d4bdf3d"
      vmhds[:family] = "premium"
      expect(Al::Allocation.new(vmhds, req).score).to eq(-1)
    end

    it "respects location preferences" do
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      score_no_preference = Al::Allocation.new(vmhds, req).score

      req.location_preference = [Location::HETZNER_FSN1_ID]
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(0, true))
      score_preference_met = Al::Allocation.new(vmhds, req).score

      req.location_preference = ["6b9ef786-b842-8420-8c65-c25e3d4bdf3d"]
      expect(Al::VmHostCpuAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::VmHostAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      expect(Al::StorageAllocation).to receive(:new).and_return(TestResourceAllocation.new(req.target_host_utilization, true))
      score_preference_not_met = Al::Allocation.new(vmhds, req).score

      expect(score_no_preference).to be_within(0.0001).of(score_preference_met)
      expect(score_preference_not_met).to be > score_preference_met
    end
  end

  describe "server model preference" do
    let(:req) { create_req(vm, [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => false}]) }
    let(:vmhds) {
      {location_id: Location::HETZNER_FSN1_ID,
       vm_host_id: "1d422893-2955-4c2c-b41c-f2ec70bcd60d",
       total_cpus: 12,
       total_cores: 6,
       used_cores: 1,
       total_hugepages_1g: 64,
       used_hugepages_1g: 0,
       num_storage_devices: 1,
       available_storage_gib: 100,
       total_storage_gib: 100,
       storage_devices: [{"available_storage_gib" => 100, "id" => "sd1id", "total_storage_gib" => 100}],
       vm_provisioning_count: 0,
       num_gpus: 0,
       family: "standard",
       score_offset: 0,
       server_model: "AX162-R"}
    }

    it "penalizes hosts whose server model is not preferred" do
      score_no_preference = Al::Allocation.new(vmhds, req).score

      req.server_model_preference = ["AX102", "AX162-R"]
      score_preference_met = Al::Allocation.new(vmhds, req).score

      req.server_model_preference = ["AX102"]
      score_preference_not_met = Al::Allocation.new(vmhds, req).score

      expect(score_preference_met).to eq(score_no_preference)
      expect(score_preference_not_met).to eq(score_preference_met + 10)
    end
  end

  describe "VmHostAllocation" do
    it "is valid if requested is less than or equal to used" do
      expect(Al::VmHostAllocation.new(:used_res, 100, 50, 25).is_valid).to be_truthy
      expect(Al::VmHostAllocation.new(:used_res, 100, 50, 50).is_valid).to be_truthy
    end

    it "is invalid if requested is less than used" do
      expect(Al::VmHostAllocation.new(:used_res, 100, 50, 51).is_valid).to be_falsy
    end

    it "raises an error if used is greater than total" do
      expect { Al::VmHostAllocation.new(:used_res, 100, 101, 25) }.to raise_error RuntimeError, "resource 'used_res' uses more than is available: 101 > 100"
    end

    it "returns correct update value on update" do
      expect(Al::VmHostAllocation.new(:used_res, 100, 50, 25).get_vm_host_update).to eq({used_res: Sequel[:used_res] + 25})
    end
  end

  describe "StorageAllocation" do
    let(:req) {
      Al::Request.new(
        "2464de61-7501-8374-9ab0-416caebe31da", 4, 8, 33,
        [[1, {"use_bdev_ubi" => true, "size_gib" => 22, "boot" => false}],
          [0, {"use_bdev_ubi" => false, "size_gib" => 11, "boot" => true}]],
        "ubuntu-jammy", false, 0.65, "x64", ["accepting"], [], [], [], [],
        "standard", 200,
      )
    }
    let(:vmhds) {
      {location_id: Location::HETZNER_FSN1_ID,
       num_storage_devices: 2,
       storage_devices: [{"available_storage_gib" => 10, "id" => "sd1id", "total_storage_gib" => 10},
         {"available_storage_gib" => 91, "id" => "sd2id", "total_storage_gib" => 101}],
       total_storage_gib: 111,
       available_storage_gib: 101,
       total_cores: 8,
       used_cores: 3,
       total_hugepages_1g: 22,
       used_hugepages_1g: 9,
       vm_host_id: "the_id"}
    }

    it "can allocate storage on the same device" do
      req.distinct_storage_devices = false
      req.storage_volumes = [[1, {"size_gib" => 12}], [0, {"size_gib" => 12}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.volume_to_device_map).to eq({1 => "sd2id", 0 => "sd2id"})
    end

    it "can allocate storage on distinct devices" do
      req.distinct_storage_devices = true
      req.storage_volumes = [[1, {"size_gib" => 50}], [0, {"size_gib" => 10}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.volume_to_device_map).to eq({1 => "sd2id", 0 => "sd1id"})
    end

    it "fails if there is not enough space available" do
      req.storage_gib = 10000
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_falsey
    end

    it "skips a device that would be left with less than the reserved space" do
      reserved = Al::StorageAllocation::RESERVED_STORAGE_GIB
      vmhds[:storage_devices] = [{"available_storage_gib" => reserved + 100, "id" => "sd1id", "total_storage_gib" => reserved + 100},
        {"available_storage_gib" => reserved + 500, "id" => "sd2id", "total_storage_gib" => reserved + 500}]
      vmhds[:available_storage_gib] = 2 * reserved + 600
      vmhds[:total_storage_gib] = 2 * reserved + 600
      req.storage_gib = 150
      req.storage_volumes = [[0, {"size_gib" => 150}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.volume_to_device_map).to eq({0 => "sd2id"})
    end

    it "uses the smallest device that keeps the reserved space" do
      reserved = Al::StorageAllocation::RESERVED_STORAGE_GIB
      vmhds[:storage_devices] = [{"available_storage_gib" => reserved + 100, "id" => "sd1id", "total_storage_gib" => reserved + 100},
        {"available_storage_gib" => reserved + 500, "id" => "sd2id", "total_storage_gib" => reserved + 500}]
      vmhds[:available_storage_gib] = 2 * reserved + 600
      vmhds[:total_storage_gib] = 2 * reserved + 600
      req.storage_gib = 50
      req.storage_volumes = [[0, {"size_gib" => 50}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.volume_to_device_map).to eq({0 => "sd1id"})
    end

    it "uses the reserved space if no device can hold the volume without it" do
      req.storage_gib = 50
      req.storage_volumes = [[0, {"size_gib" => 50}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.volume_to_device_map).to eq({0 => "sd2id"})
    end

    it "reduces_large_device_multiples? is false when volumes were never mapped to devices" do
      req.storage_gib = 10000
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_falsey
      expect(storage_allocation.reduces_large_device_multiples?).to be false
    end

    it "fails if distinct devices are requested but not available" do
      req.distinct_storage_devices = true
      req.storage_volumes = [[1, {"size_gib" => 1}], [0, {"size_gib" => 1}], [2, {"size_gib" => 1}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_falsey
    end

    it "can calculate utilization" do
      req.storage_gib = 101
      req.storage_volumes = [[0, {"size_gib" => 91}], [1, {"size_gib" => 10}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.utilization).to be_within(0.0001).of(1)

      req.storage_gib = 2
      req.storage_volumes = [[0, {"size_gib" => 1}], [1, {"size_gib" => 1}]]
      storage_allocation = Al::StorageAllocation.new(vmhds, req)
      expect(storage_allocation.is_valid).to be_truthy
      expect(storage_allocation.utilization).to be_within(0.01).of(0.1)
    end
  end

  describe "update" do
    let(:vol) {
      [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false}]
    }

    before do
      vmh = create_vm_host(net6: "fd10:9b0b:6b4b:8fbb::/64", total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
    end

    it "updates resources" do
      vm = create_vm
      vmh = VmHost.first
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g
      available_storage = vmh.storage_devices.sum { it.available_storage_gib }
      storage_volumes = [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes)
      vmh.reload
      expect(vm.vm_storage_volumes.detect { it.disk_index == 0 }.size_gib).to eq(85)
      expect(vm.vm_storage_volumes.detect { it.disk_index == 1 }.size_gib).to eq(95)
      expect(StorageDevice[vm.vm_storage_volumes.detect { it.disk_index == 0 }.storage_device_id].name).to eq("stor2")
      expect(StorageDevice[vm.vm_storage_volumes.detect { it.disk_index == 1 }.storage_device_id].name).to eq("stor1")
      expect(used_cores + vm.cores).to eq(vmh.used_cores)
      expect(used_hugepages_1g + vm.memory_gib).to eq(vmh.used_hugepages_1g)
      expect(available_storage - 180).to eq(vmh.storage_devices.sum { it.available_storage_gib })
    end

    it "updates pci devices" do
      vm = create_vm
      vmh = VmHost.first
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.1", device_class: "0420", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g
      available_storage = vmh.storage_devices.sum { it.available_storage_gib }
      storage_volumes = [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes, gpu_count: 1)
      vmh.reload
      expect(vm.vm_storage_volumes.detect { it.disk_index == 0 }.size_gib).to eq(85)
      expect(vm.vm_storage_volumes.detect { it.disk_index == 1 }.size_gib).to eq(95)
      expect(StorageDevice[vm.vm_storage_volumes.detect { it.disk_index == 0 }.storage_device_id].name).to eq("stor2")
      expect(StorageDevice[vm.vm_storage_volumes.detect { it.disk_index == 1 }.storage_device_id].name).to eq("stor1")
      expect(used_cores + vm.cores).to eq(vmh.used_cores)
      expect(used_hugepages_1g + vm.memory_gib).to eq(vmh.used_hugepages_1g)
      expect(available_storage - 180).to eq(vmh.storage_devices.sum { it.available_storage_gib })
      expect(vmh.pci_devices.map { it.vm_id }).to eq([vm.id, vm.id])
    end

    it "allocates the NICs paired with the GPUs, and leaves those of GPUs in other VMs alone" do
      vm = create_vm
      vmh = VmHost.first
      gpus = [104, 72, 47].map.with_index(1) do |iommu_group, i|
        PciDevice.create(vm_host_id: vmh.id, slot: "#{i}c:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group:)
      end
      nics = gpus.map.with_index(1) do |gpu, i|
        PciDevice.create(vm_host_id: vmh.id, slot: "#{i}9:00.0", device_class: "0207", vendor: "15b3", device: "1023", numa_node: 0, iommu_group: 200 + i, gpu_id: gpu.id)
      end
      other_vm = create_vm(vm_host_id: vmh.id, local_vetho_ip: "169.254.0.10")
      gpus[1].update(vm_id: other_vm.id)
      storage_volumes = [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes, gpu_count: 2)
      expect(vm.pci_devices.map(&:slot)).to contain_exactly("1c:00.0", "19:00.0", "3c:00.0", "39:00.0")
      expect(other_vm.pci_devices.map(&:slot)).to eq(["2c:00.0"])
      expect(nics[1].reload.vm_id).to be_nil
    end

    it "prefers gpus on single numa node" do
      vm = create_vm
      vmh = VmHost.first
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 1)
      PciDevice.create(vm_host_id: vmh.id, slot: "02:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 2)
      PciDevice.create(vm_host_id: vmh.id, slot: "03:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh.id, slot: "04:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 2, iommu_group: 4)
      PciDevice.create(vm_host_id: vmh.id, slot: "05:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: nil, iommu_group: 5)
      described_class.allocate(vm, [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}], gpu_count: 2)
      vmh.reload
      expect(vm.pci_devices.map(&:iommu_group)).to contain_exactly(2, 3)
    end

    it "can allocate gpus across numa nodes" do
      vm = create_vm
      vmh = VmHost.first
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 1)
      PciDevice.create(vm_host_id: vmh.id, slot: "02:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 2)
      PciDevice.create(vm_host_id: vmh.id, slot: "03:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh.id, slot: "04:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 2, iommu_group: 4)
      PciDevice.create(vm_host_id: vmh.id, slot: "05:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: nil, iommu_group: 5)
      described_class.allocate(vm, [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}], gpu_count: 5)
      vmh.reload
      expect(vm.pci_devices.map(&:iommu_group)).to contain_exactly(1, 2, 3, 4, 5)
    end

    it "allocates gpus to best fitting numa node" do
      vm = create_vm
      vmh = VmHost.first
      PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 1)
      PciDevice.create(vm_host_id: vmh.id, slot: "02:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 2)
      PciDevice.create(vm_host_id: vmh.id, slot: "03:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh.id, slot: "04:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 4)
      PciDevice.create(vm_host_id: vmh.id, slot: "05:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 1, iommu_group: 5)
      described_class.allocate(vm, [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}], gpu_count: 2)
      vmh.reload
      expect(vm.pci_devices.map(&:iommu_group)).to contain_exactly(1, 3)
    end

    it "allocates a GPU partition" do
      vm = create_vm
      vmh = VmHost.first

      pci_devices = (1..4).map do |i|
        PciDevice.create(
          vm_host_id: vmh.id,
          slot: format("0%d:00.0", i),
          device_class: "0302",
          vendor: "vd",
          device: "27b0",
          numa_node: i - 1,
          iommu_group: i,
        )
      end

      gp = GpuPartition.create(vm_host_id: vmh.id, vm_id: nil, partition_id: 1, gpu_count: 4)
      pci_devices.each do |pci|
        DB[:gpu_partitions_pci_devices].insert(gpu_partition_id: gp.id, pci_device_id: pci.id)
      end

      described_class.allocate(vm, [{"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}], gpu_count: 4)
      vmh.reload
      expect(vm.pci_devices.map(&:iommu_group)).to contain_exactly(1, 2, 3, 4)
      expect(vm.gpu_partition.id).to eq(gp.id)
    end

    it "allocates to non-overlapping GPU partition" do
      vm = create_vm
      vmh = VmHost.first

      pci_devices = (1..4).map do |i|
        PciDevice.create(
          vm_host_id: vmh.id,
          slot: format("0%d:00.0", i),
          device_class: "0302",
          vendor: "vd",
          device: "27b0",
          numa_node: i - 1,
          iommu_group: i,
        )
      end

      gp_4 = GpuPartition.create(vm_host_id: vmh.id, vm_id: nil, partition_id: 1, gpu_count: 4)
      pci_devices.each.with_index(2) do |pci, idx|
        gp_1 = GpuPartition.create(vm_host_id: vmh.id, vm_id: nil, partition_id: idx, gpu_count: 1)
        DB[:gpu_partitions_pci_devices].insert(gpu_partition_id: gp_1.id, pci_device_id: pci.id)
        DB[:gpu_partitions_pci_devices].insert(gpu_partition_id: gp_4.id, pci_device_id: pci.id)
      end

      vol = [{"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]

      expect {
        described_class.allocate(vm, vol, gpu_count: 2)
      }.to raise_error(Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/)

      described_class.allocate(vm, vol, gpu_count: 1)
      vmh.reload
      expect(vm.gpu_partition.id).not_to eq(gp_4.id)

      expect {
        described_class.allocate(vm, vol, gpu_count: 4)
      }.to raise_error(Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/)
    end

    it "allocates VMs on a host owned by a project only for that project, unless the host is forced" do
      vmh = VmHost.first
      vm = create_vm
      vmh.update(project_id: vm.project_id)

      described_class.allocate(vm, vol)
      expect(vm.reload.vm_host_id).to eq(vmh.id)

      other_vm = create_vm
      expect {
        described_class.allocate(other_vm, vol)
      }.to raise_error(RuntimeError, /no space left on any eligible host/)

      described_class.allocate(other_vm, vol, host_filter: [vmh.id])
      expect(other_vm.reload.vm_host_id).to eq(vmh.id)
    end

    it "allows concurrent allocations" do
      vmh = VmHost.first
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g
      available_storage = vmh.storage_devices.sum { it.available_storage_gib }
      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al1.update(vm1)
      al2.update(vm2)
      vmh.reload
      expect(used_cores + vm1.cores + vm2.cores).to eq(vmh.used_cores)
      expect(used_hugepages_1g + vm1.memory_gib + vm2.memory_gib).to eq(vmh.used_hugepages_1g)
      expect(available_storage - 10).to eq(vmh.storage_devices.sum { it.available_storage_gib })
    end

    it "fails concurrent allocations if core constraints are violated" do
      vmh = VmHost.first
      vmh.update(used_cores: vmh.used_cores + 6)
      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al1.update(vm1)
      expect { al2.update(vm2) }.to raise_error(Sequel::CheckConstraintViolation, /core_allocation_limit/)
    end

    it "fails concurrent allocations if memory constraints are violated" do
      vmh = VmHost.first
      vmh.update(used_hugepages_1g: vmh.used_hugepages_1g + 37)
      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al1.update(vm1)
      expect { al2.update(vm2) }.to raise_error(Sequel::CheckConstraintViolation, /hugepages_allocation_limit/)
    end

    it "fails concurrent allocations if storage constraints are violated" do
      vm1 = create_vm
      vm2 = create_vm
      vol = [{"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al1.update(vm1)
      expect { al2.update(vm2) }.to raise_error(Sequel::CheckConstraintViolation, /available_storage_gib_non_negative/)
    end

    it "fails concurrent allocations of gpus" do
      PciDevice.create(vm_host_id: VmHost.first.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: VmHost.first.id, slot: "01:00.1", device_class: "0420", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol, gpu_count: 1)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol, gpu_count: 1)).first
      al1.update(vm1)
      expect { al2.update(vm2) }.to raise_error(RuntimeError, "concurrent GPU allocation")
    end

    it "fails an allocation of gpus if a concurrent allocation took one of them, with other devices in their iommu groups" do
      [3, 4].each do |group|
        PciDevice.create(vm_host_id: VmHost.first.id, slot: "0#{group}:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: group)
        PciDevice.create(vm_host_id: VmHost.first.id, slot: "0#{group}:00.1", device_class: "0403", vendor: "10de", device: "22bc", numa_node: 0, iommu_group: group)
      end
      vm1 = create_vm
      vm2 = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm1, vol, gpu_count: 2)).first
      PciDevice.where(iommu_group: 3).update(vm_id: vm2.id)
      expect { al.update(vm1) }.to raise_error(RuntimeError, "concurrent GPU allocation")
    end

    it "fails concurrent allocations of gpu partitions" do
      pci = PciDevice.create(vm_host_id: VmHost.first.id, slot: "01:00.0", device_class: "0302", vendor: "vd", device: "27b0", numa_node: 0, iommu_group: 3)
      gp = GpuPartition.create(vm_host_id: VmHost.first.id, vm_id: nil, partition_id: 1, gpu_count: 1)
      DB[:gpu_partitions_pci_devices].insert(gpu_partition_id: gp.id, pci_device_id: pci.id)
      vm1 = create_vm
      vm2 = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm1, vol, gpu_count: 1)).first
      GpuPartition.where(id: gp.id).update(vm_id: vm2.id)
      expect { al.update(vm1) }.to raise_error(RuntimeError, "concurrent GPU partition allocation")
    end

    it "allocates with fresh values on a host a concurrent allocation used, if it still fits" do
      vmh = VmHost.first
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g
      vm1 = create_vm
      vm2 = create_vm
      vol = [{"size_gib" => 60, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      expect(VmHost).not_to receive(:[])
      expect(al1.allocate(vm1)).not_to be_nil
      expect(al2.allocate(vm2)).not_to be_nil
      vmh.reload
      expect(used_cores + vm1.cores + vm2.cores).to eq(vmh.used_cores)
      expect(used_hugepages_1g + vm1.memory_gib + vm2.memory_gib).to eq(vmh.used_hugepages_1g)
      expect(vmh.storage_devices.to_h { [it.name, it.available_storage_gib] }).to eq("stor1" => 40, "stor2" => 30)
    end

    it "skips a host locked by a concurrent allocation" do
      al = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      expect(VmHost).to receive(:dataset).and_return(VmHost.where(false))
      expect(al.allocate(create_vm)).to be_nil
    end

    it "skips a host a concurrent allocation filled up" do
      vmh = VmHost.first
      vmh.update(used_hugepages_1g: vmh.used_hugepages_1g + 37)
      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      expect(al1.allocate(vm1)).not_to be_nil
      expect(al2.allocate(vm2)).to be_nil
      expect(vm2.reload.vm_host_id).to be_nil
      expect(vmh.reload.used_hugepages_1g).to eq(2 + 37 + vm1.memory_gib)
    end

    it "skips a host whose storage a concurrent allocation took" do
      vm1 = create_vm
      vm2 = create_vm
      vol = [{"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}]
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol)).first
      expect(al1.allocate(vm1)).not_to be_nil
      expect(al2.allocate(vm2)).to be_nil
      expect(vm2.reload.vm_host_id).to be_nil
    end

    it "succeeds allocation when track_written is set and host has vhost block backend v0.4.1+" do
      vmh = VmHost.first
      create_vhost_block_backend(vm_host_id: vmh.id, version: "v0.4.1", allocation_weight: 100)

      vm = create_vm
      vol = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false, "track_written" => true, "vring_workers" => 1}]
      create_storage_volumes(vm, vol)
      described_class.allocate(vm, vol)
      expect(vm.reload.vm_host_id).to eq(vmh.id)
      expect(vm.vm_storage_volumes.first.track_written).to be(true)
    end

    it "fails allocation when track_written is set but no host has vhost block backend v0.4.1+" do
      vm = create_vm
      vol = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false, "track_written" => true}]
      expect { described_class.allocate(vm, vol) }.to raise_error(Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/)
    end

    it "allocates without boot image filter when using machine_image_version_id" do
      create_vhost_block_backend(vm_host_id: VmHost.first.id, version: "v0.4.1", allocation_weight: 100)
      vm = create_vm
      miv = create_machine_image_version_metal
      vol = [{
        "size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false,
        "boot" => true, "machine_image_version_id" => miv.id,
        "vring_workers" => 1,
      }]
      create_storage_volumes(vm, vol)
      BootImage.dataset.destroy
      described_class.allocate(vm, vol)
      expect(vm.vm_storage_volumes.first.boot_image_id).to be_nil
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to eq(miv.id)
    end

    it "allocates without boot image filter when using remote_storage_server_id" do
      create_vhost_block_backend(vm_host_id: VmHost.first.id, version: "v0.5.1", allocation_weight: 100)
      vm = create_vm
      source_vm = create_archive_ready_vm(project_id: vm.project_id, name: "source-vm")
      source_vm.strand.update(label: "stopped_by_admin")
      create_vhost_block_backend(vm_host_id: source_vm.vm_host_id, version: "v0.5.1", allocation_weight: 100)
      VmHost.dataset.update(total_cpus: 96, total_cores: 96, used_cores: 2)
      rss = Prog::Storage::RemoteStorageServer::Nexus.assemble(source_vm.vm_storage_volumes.first.id).subject
      vol = [{
        "size_gib" => 5, "encrypted" => true,
        "boot" => true, "remote_storage_server_id" => rss.id,
        "vring_workers" => 1,
      }]
      create_storage_volumes(vm, vol)
      BootImage.dataset.destroy
      described_class.allocate(vm, vol)
      expect(vm.vm_storage_volumes.first.boot_image_id).to be_nil
      expect(vm.vm_storage_volumes.first.remote_storage_server_id).to eq(rss.id)
    end

    it "fails allocation when machine_image_version_id is set but no host has vhost block backend v0.4.1+" do
      vm = create_vm
      miv = create_machine_image_version_metal
      vol = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => true, "machine_image_version_id" => miv.id}]
      create_storage_volumes(vm, vol)
      expect { described_class.allocate(vm, vol) }.to raise_error(Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/)
    end

    it "can have empty allocation state filter" do
      vmh = VmHost.first
      vmh.update(allocation_state: "draining")
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, allocation_state_filter: [])).first
      expect(al).to be_truthy
    end

    it "can have empty family filter" do
      vmh = VmHost.first
      vmh.update(family: "premium")
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, family_filter: [])).first
      expect(al).to be_truthy
    end

    it "uses vhost block backend if available" do
      vmh = VmHost.first
      vhost_backend = create_vhost_block_backend(vm_host_id: vmh.id)
      vm = create_vm
      storage_volumes = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false, "vring_workers" => 3}]
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes)
      volume = vm.vm_storage_volumes.first
      expect(volume.vhost_block_backend_id).to eq(vhost_backend.id)
      expect(volume.spdk_installation_id).to be_nil
      expect(volume.vring_workers).to eq(3)
    end

    it "assigns correct params to each volume when volumes have different sizes" do
      vmh = VmHost.first
      vhost_backend = create_vhost_block_backend(vm_host_id: vmh.id)
      vm = create_vm
      volumes = [
        {"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => true, "vring_workers" => 2},
        {"size_gib" => 20, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false, "vring_workers" => 3},
        {"size_gib" => 14, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false, "vring_workers" => 1},
      ]
      create_storage_volumes(vm, volumes)
      described_class.allocate(vm, volumes)
      vol1 = vm.vm_storage_volumes.find { |v| v.disk_index == 0 }
      vol2 = vm.vm_storage_volumes.find { |v| v.disk_index == 1 }
      vol3 = vm.vm_storage_volumes.find { |v| v.disk_index == 2 }
      expect(vol1.size_gib).to eq(5)
      expect(vol1.vhost_block_backend_id).to eq(vhost_backend.id)
      expect(vol1.vring_workers).to eq(2)
      expect(vol2.size_gib).to eq(20)
      expect(vol2.vhost_block_backend_id).to eq(vhost_backend.id)
      expect(vol2.vring_workers).to eq(3)
      expect(vol3.size_gib).to eq(14)
      expect(vol3.vhost_block_backend_id).to eq(vhost_backend.id)
      expect(vol3.vring_workers).to eq(1)
    end

    it "uses SPDK if vhost block backend has allocation_weight 0" do
      vmh = VmHost.first
      create_vhost_block_backend(vm_host_id: vmh.id, allocation_weight: 0)
      storage_volumes = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false, "vring_workers" => 3}]
      vm = create_vm
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes)
      volume = vm.vm_storage_volumes.first
      expect(volume.vhost_block_backend_id).to be_nil
      expect(volume.spdk_installation_id).to eq(vmh.spdk_installations.first.id)
      expect(volume.vring_workers).to be_nil
    end

    it "allocates the latest active boot image for boot volumes" do
      vmh = VmHost.first
      BootImage.where(vm_host_id: vmh.id).update(activated_at: nil)
      bi = BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "20230303", activated_at: Time.now, size_gib: 3)
      BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "20200101", activated_at: Time.now, size_gib: 3)
      BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "20240404", activated_at: nil, size_gib: 3)
      vm = create_vm
      storage_volumes = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => true, "boot" => true}]
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes)
      expect(vm.vm_storage_volumes.first.boot_image_id).to eq(bi.id)
    end

    it "fails if no active boot images are available" do
      vmh = VmHost.first
      BootImage.where(vm_host_id: vmh.id).update(activated_at: nil)
      vm = create_vm
      expect {
        described_class.allocate(vm, [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => true, "boot" => true}])
      }.to raise_error(Scheduling::Allocator::NoSpaceLeft, /no space left on any eligible host/)
    end

    it "allocates the latest active image for read-only volumes" do
      vmh = VmHost.first
      BootImage.where(vm_host_id: vmh.id).update(activated_at: nil)
      bi = BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "20230303", activated_at: Time.now, size_gib: 3)
      mi = BootImage.create(vm_host_id: vmh.id, name: "ai-model-test-model", version: "20240406", activated_at: Time.now, size_gib: 3)
      BootImage.create(vm_host_id: vmh.id, name: "ai-model-test-model", version: "20240404", activated_at: Time.now, size_gib: 3)
      storage_volumes = [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => true, "boot" => true}, {"size_gib" => 0, "read_only" => true, "image" => "ai-model-test-model", "boot" => false, "encrypted" => false, "use_bdev_ubi" => false}]
      vm = create_vm
      create_storage_volumes(vm, storage_volumes)
      described_class.allocate(vm, storage_volumes)
      expect(vm.vm_storage_volumes.first.boot_image_id).to eq(bi.id)
      expect(vm.vm_storage_volumes.last.boot_image_id).to eq(mi.id)
    end

    it "calls update_vm" do
      vm = create_vm
      expect(Al::Allocation).to receive(:update_vm).with(VmHost.first, vm, needs_ip4_allocation: false)
      described_class.allocate(vm, vol)
    end

    it "allocates the vm to a host with IPv4 address" do
      vmh = VmHost.first
      vm = create_vm(ip4_enabled: true)
      Sshable.create_with_id(vm)
      Al::Allocation.update_vm(vmh, vm, needs_ip4_allocation: true)

      expect(vm.reload.assigned_vm_address).not_to be_nil
      expect(vm.sshable.host).to eq(vm.ip4_string)
    end

    it "fails if there is no ip address available but the vm is ip4 enabled" do
      vmh = VmHost.first
      other_vm = create_vm
      vmh.assigned_subnets.each do |address|
        address.cidr.len.times { |i| AssignedVmAddress.create(dst_vm_id: other_vm.id, ip: address.cidr.nth(i).to_s, address_id: address.id) }
      end
      vm = create_vm(ip4_enabled: true)
      expect { Al::Allocation.update_vm(vmh, vm, needs_ip4_allocation: true) }.to raise_error(RuntimeError, /no ip4 addresses left/)
    end

    it "allocates standard VM correctly on arm64 host" do
      vmh = create_vm_host(arch: "arm64", total_cpus: 8, total_cores: 8, used_cores: 1, total_hugepages_1g: 26, used_hugepages_1g: 3, net6: "2001:db8::/64")
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      (0..8).each do |i|
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: i, io: i < 1)
      end

      used_cores = vmh.used_cores
      used_memory = vmh.used_hugepages_1g

      vm = create_vm_from_size("standard-2", "arm64")
      described_class.allocate(vm, [{"size_gib" => 85, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 95, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}])
      vmh.reload
      vm.reload

      # Expect the number of vcpus to match the number of cores
      expect(vm.vcpus).to eq(2)
      expect(vm.cores).to eq(2)
      expect(vm.memory_gib).to eq(6)
      expect(vmh.used_cores).to eq(used_cores + vm.cores)
      expect(vmh.used_hugepages_1g).to eq(used_memory + vm.memory_gib)
    end

    it "updates associations on pre-existing storage volumes" do
      vm = create_vm
      vm.create_storage_volumes([
        {boot: true, size_gib: 5, encrypted: false, track_written: false},
      ])
      existing_id = vm.vm_storage_volumes_dataset.first.id

      described_class.allocate(vm, [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => true}])

      volumes = vm.vm_storage_volumes_dataset.all
      expect(volumes.length).to eq 1
      expect(volumes.first.id).to eq(existing_id)
      expect(volumes.first.storage_device_id).not_to be_nil
      expect(volumes.first.spdk_installation_id).not_to be_nil
    end
  end

  describe "project and host selection with slices" do
    let(:vol) {
      [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false}]
    }

    before do
      vmh = create_vm_host(total_mem_gib: 64, total_sockets: 2, total_dies: 2, total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2, net6: "fd10:9b0b:6b4b:8fbb::/64")
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      (0..16).each do |i|
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: i, io: i < 2)
      end
    end

    it "creates a VM with no slice if slices not accepted" do
      vmh = VmHost.first
      expect(vmh.accepts_slices).to be(false)

      vm = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      expect(al).not_to be_nil
      al.update(vm)

      # The VM should be allocated with no slice
      expect(vm.vm_host_slice).to be_nil
    end

    it "creates a VM in slice if slices are accepted" do
      vmh = VmHost.first
      vmh.allow_slices
      expect(vmh.accepts_slices).to be(true)

      vm = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      expect(al).not_to be_nil
      al.update(vm)

      # The VM should be allocated with no slice
      expect(vm.vm_host_slice).not_to be_nil
    end

    it "creates a VM with no slice on a host that does not accept slices" do
      vmh = VmHost.first
      expect(vmh.accepts_slices).to be(false)

      vm = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: false)).first
      expect(al).not_to be_nil
      al.update(vm)

      # The VM should be allocated with no slice
      expect(vm.vm_host_slice).to be_nil
    end

    it "fails to create a VM with no slice if no host available" do
      vmh = VmHost.first
      vmh.allow_slices
      expect(vmh.accepts_slices).to be(true)

      vm = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: false)).first
      expect(al).to be_nil
    end
  end

  describe "slice selection" do
    let(:vol) {
      [{"size_gib" => 5, "use_bdev_ubi" => false, "encrypted" => false, "boot" => false}]
    }

    before do
      vmh = create_vm_host(total_mem_gib: 64, total_sockets: 2, total_dies: 2, net6: "fd10:9b0b:6b4b:8fbb::/64", total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2, accepts_slices: true)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      (0..16).each do |i|
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: i, io: i < 2)
      end
    end

    it "slice allocation fails on overbooked host" do
      vh = VmHost.first
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: (2..7), memory_gib: 24)
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl2", vh, family: "standard", allowed_cpus: (8..15), memory_gib: 32)

      vh.update(used_cores: 8, used_hugepages_1g: 24)

      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      expect(al).to be_nil
    end

    it "creates a vm with a slice" do
      vm = create_vm
      create_storage_volumes(vm, vol)
      vmh = VmHost.first
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g

      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      al.update(vm)
      vmh.reload

      expected_slice_name = "#{vm.family}_#{vm.inhost_name}"

      # Validate the slice got created
      expect(vmh.slices.size).to eq(1)
      slice = vmh.slices.first
      expect(vm.vm_host_slice).not_to be_nil
      expect(vm.vm_host_slice.id).to eq(slice.id)

      # Create a real nic to generate params_json so we can check the slice_name
      ps = PrivateSubnet.create(name: "test-ps", location_id: Location::HETZNER_FSN1_ID, net6: "2001:db8::/64", net4: "10.0.0.0/24", project_id: vm.project.id)
      Nic.create(vm_id: vm.id, private_subnet_id: ps.id, name: "test-nic", mac: "00:00:00:00:00:01",
        private_ipv4: "10.0.0.2/32", private_ipv6: "2001:db8::2/128", state: "active")
      vm.reload
      expect(JSON.parse(vm.params_json).fetch("slice_name")).to eq(expected_slice_name + ".slice")

      # Validate the slice properties
      expect(slice.name).to eq(expected_slice_name)
      expect(slice.allowed_cpus_cgroup).to eq("2-3")
      expect(slice.is_shared).to be(false)
      expect(slice.cores).to eq(1)
      expect(slice.total_cpu_percent).to eq(200)
      expect(slice.total_memory_gib).to eq(8)
      expect(slice.vm_host_id).to eq(vmh.id)

      expect(vmh.used_cores).to eq(used_cores + slice.cores)
      expect(vmh.used_hugepages_1g).to eq(used_hugepages_1g + slice.total_memory_gib)
    end

    it "allows multiple allocations with slice" do
      vmh = VmHost.first
      used_cores = vmh.used_cores
      used_hugepages_1g = vmh.used_hugepages_1g
      available_storage = vmh.storage_devices.sum { it.available_storage_gib }

      vm1 = create_vm
      vm2 = create_vm
      al1 = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      al2 = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      al1.update(vm1)
      al2.update(vm2)
      vmh.reload
      expect(vmh.used_cores).to eq(used_cores + vm1.vm_host_slice.cores + vm2.vm_host_slice.cores)
      expect(vmh.used_hugepages_1g).to eq(used_hugepages_1g + vm1.vm_host_slice.total_memory_gib + vm2.vm_host_slice.total_memory_gib)
      expect(vmh.storage_devices.sum { it.available_storage_gib }).to eq(available_storage - 10)
    end

    it "finds a disjoined cpuset" do
      vh = VmHost.first
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: (2..5), memory_gib: 16)
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl2", vh, family: "standard", allowed_cpus: (8..11), memory_gib: 16)

      vm = create_vm(vcpus: 4, memory_gib: 16, cpu_percent_limit: 400)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      al.update(vm)
      vh.reload

      slice = vm.vm_host_slice
      expect(slice).not_to be_nil
      expect(slice.allowed_cpus_cgroup).to eq("6-7,12-13")
    end

    it "places a burstable vm in an new slice" do
      vh = VmHost.first
      first_slice = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "burstable", allowed_cpus: (2..3), memory_gib: 8, is_shared: true).subject
      first_slice.update(used_cpu_percent: 200, used_memory_gib: 8, enabled: true)
      vh.update(total_cores: 4, total_cpus: 8, used_cores: 2, total_hugepages_1g: 27, used_hugepages_1g: 10)
      vh.reload
      used_cores = vh.used_cores
      used_hugepages_1g = vh.used_hugepages_1g

      vm = create_vm(family: "burstable", vcpus: 1, memory_gib: 2, cpu_percent_limit: 50, cpu_burst_percent_limit: 50)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true, require_shared_slice: true)).first
      expect(al).not_to be_nil

      al.update(vm)
      vh.reload

      expect(vm.vcpus).to eq(1)
      expect(vm.cores).to eq(0)
      expect(vm.memory_gib).to eq(2)

      slice = vm.vm_host_slice
      expect(slice).not_to be_nil
      expect(slice.id).not_to eq(first_slice.id)
      expect(slice.allowed_cpus_cgroup).to eq("4-5")
      expect(slice.cores).to eq(1)
      expect(slice.total_cpu_percent).to eq(200)
      expect(slice.used_cpu_percent).to eq(50)
      expect(slice.total_memory_gib).to eq(8)
      expect(slice.used_memory_gib).to eq(2)
      expect(vh.slices.size).to eq(2)
      expect(vh.used_cores).to eq(used_cores + slice.cores)
      expect(vh.used_hugepages_1g).to eq(used_hugepages_1g + slice.total_memory_gib)
    end

    it "places a burstable vm in an existing slice" do
      vh = VmHost.first
      slice1 = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: (2..5), memory_gib: 16, is_shared: false).subject
      slice2 = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl2", vh, family: "burstable", allowed_cpus: (6..7), memory_gib: 8, is_shared: true).subject
      slice1.update(used_cpu_percent: 400, used_memory_gib: 16, enabled: true)
      slice2.update(used_cpu_percent: 100, used_memory_gib: 4, enabled: true)
      vh.update(total_cores: 4, total_cpus: 8, used_cores: 4, total_hugepages_1g: 27, used_hugepages_1g: 26)
      vh.reload
      used_cores = vh.used_cores
      used_hugepages_1g = vh.used_hugepages_1g

      vm = create_vm(family: "burstable", vcpus: 2, memory_gib: 4, cpu_percent_limit: 100, cpu_burst_percent_limit: 100)
      req = create_req(vm, vol, use_slices: true, require_shared_slice: true)

      candidates = Al::Allocation.candidate_hosts(req)
      expect(candidates.size).to eq(1)

      al = Al::Allocation.new(candidates[0], req)
      expect(al.is_valid).to be_truthy

      al.update(vm)
      vh.reload

      slice = vm.vm_host_slice
      expect(slice).not_to be_nil
      expect(slice.id).to eq(slice2.id)
      expect(vh.used_cores).to eq(used_cores)
      expect(vh.used_hugepages_1g).to eq(used_hugepages_1g)
    end

    it "prefers a host with available slice for burstables" do
      vh1 = VmHost.first
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh1, family: "standard", allowed_cpus: (2..5), memory_gib: 16, is_shared: false)
        .subject
        .update(used_cpu_percent: 400, used_memory_gib: 16, enabled: true) # Full
      Prog::Vm::VmHostSliceNexus.assemble_with_host("sl2", vh1, family: "burstable", allowed_cpus: (6..7), memory_gib: 8, is_shared: true)
        .subject
        .update(used_cpu_percent: 100, used_memory_gib: 4, enabled: true)  # Partially filled in
      vh1.update(total_cores: 4, total_cpus: 8, used_cores: 4, total_hugepages_1g: 27, used_hugepages_1g: 26)
      vh1.reload

      # Create a second host
      vh2 = create_vm_host(total_sockets: 2, total_dies: 2, total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2, accepts_slices: true)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vh2.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vh2.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vh2, vm_host_id: vh2.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.1.2.0/30", routed_to_host_id: vh2.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vh2.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vh2.id, slot: "01:00.1", device_class: "0420", vendor: "vd", device: "dv2", numa_node: 0, iommu_group: 3)
      vh2.update(used_cores: 4, used_hugepages_1g: 26)
      vh2.reload

      # Expect the first host to be picked, to fill in the available slice
      vm = create_vm(family: "burstable", vcpus: 1, memory_gib: 2, cpu_percent_limit: 50, cpu_burst_percent_limit: 50)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true, require_shared_slice: true)).first
      expect(al).not_to be_nil

      al.update(vm)
      expect(vm.vm_host.id).to eq(vh1.id)
    end

    it "fails if slice is not enabled" do
      vh = VmHost.first
      slice1 = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: (2..5), memory_gib: 16, is_shared: false).subject
      slice2 = Prog::Vm::VmHostSliceNexus.assemble_with_host("sl2", vh, family: "burstable", allowed_cpus: (6..7), memory_gib: 8, is_shared: true).subject
      slice1.update(used_cpu_percent: 400, used_memory_gib: 16, enabled: true)
      slice2.update(used_cpu_percent: 100, used_memory_gib: 4, enabled: true)
      vh.update(total_cores: 4, total_cpus: 8, used_cores: 4, total_hugepages_1g: 27, used_hugepages_1g: 26)

      vm = create_vm(family: "burstable", vcpus: 1, memory_gib: 2, cpu_percent_limit: 50, cpu_burst_percent_limit: 50)
      req = create_req(vm, vol, use_slices: true, require_shared_slice: true)

      candidates = Al::Allocation.candidate_hosts(req)
      expect(candidates.size).to eq(1)

      al = Al::Allocation.new(candidates[0], req)
      expect(al.is_valid).to be_truthy

      # simulate the slice going away while being allocated
      slice2.update(enabled: false, used_cpu_percent: 0, used_memory_gib: 0)

      expect { al.update(vm) }.to raise_error RuntimeError, "failed to update slice"
    end

    it "allocates with no slice if no host available for standard" do
      # mark the first host as full
      vmh1 = VmHost.first
      vmh1.update(used_cores: vmh1.total_cores, used_hugepages_1g: vmh1.total_hugepages_1g)

      # create a second host
      vmh2 = create_vm_host(accepts_slices: false, net6: "2001:db8::/64", total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh2, vm_host_id: vmh2.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.2.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      (0..16).each do |i|
        VmHostCpu.create(vm_host_id: vmh2.id, cpu_number: i, io: i < 2)
      end

      vm = create_vm
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      expect(al).not_to be_nil
      al.update(vm)

      expect(vm.vm_host.id).to eq(vmh2.id)
      expect(vm.vm_host_slice).to be_nil
      expect(vm.cores).to eq(1)
    end

    it "fails if no host with accepts_slices is available for burstable" do
      # mark the first host as full
      vmh1 = VmHost.first
      vmh1.update(used_cores: vmh1.total_cores, used_hugepages_1g: vmh1.total_hugepages_1g)

      # create a second host
      vmh2 = create_vm_host(accepts_slices: false, net6: "2001:db8::/64", total_cpus: 16, total_cores: 8, used_cores: 1, total_hugepages_1g: 54, used_hugepages_1g: 2)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh2.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh2.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh2, vm_host_id: vmh2.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "1.2.1.0/30", routed_to_host_id: vmh2.id).populate_ipv4_addresses
      PciDevice.create(vm_host_id: vmh2.id, slot: "01:00.0", device_class: "0300", vendor: "vd", device: "dv1", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vmh2.id, slot: "01:00.1", device_class: "0420", vendor: "vd", device: "dv2", numa_node: 0, iommu_group: 3)
      (0..16).each do |i|
        VmHostCpu.create(vm_host_id: vmh2.id, cpu_number: i, io: i < 2)
      end

      vm = create_vm(family: "burstable", vcpus: 1, memory_gib: 2, cpu_percent_limit: 50, cpu_burst_percent_limit: 50)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true, require_shared_slice: true)).first
      expect(al).to be_nil
    end

    it "allocates VMs in slice correctly on arm64 host" do
      # create an arm64 host
      vmh = create_vm_host(accepts_slices: true, arch: "arm64", total_cpus: 12, total_cores: 12, used_cores: 1, total_hugepages_1g: 43, used_hugepages_1g: 3, net6: "2001:db8::/64")
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor2", available_storage_gib: 90, total_storage_gib: 90)
      SpdkInstallation.create_with_id(vmh, vm_host_id: vmh.id, version: "v1", allocation_weight: 100)
      Address.create(cidr: "2.1.1.0/30", routed_to_host_id: vmh.id).populate_ipv4_addresses
      (0..12).each do |i|
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: i, io: i < 1)
      end

      used_cores = vmh.used_cores
      used_memory = vmh.used_hugepages_1g

      # Create a standard VM in a slice
      vm = create_vm_from_size("standard-2", "arm64")
      described_class.allocate(vm, [{"size_gib" => 40, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 40, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}])
      vmh.reload
      vm.reload

      # Verify everything
      expect(vm.vcpus).to eq(2)
      expect(vm.cores).to eq(0)
      expect(vm.memory_gib).to eq(6)
      slice = vm.vm_host_slice
      expect(slice).not_to be_nil
      expect(slice.cores).to eq(2)
      expect(slice.total_memory_gib).to eq(6)
      expect(slice.total_cpu_percent).to eq(200)
      expect(slice.used_cpu_percent).to eq(200)
      expect(slice.used_memory_gib).to eq(6)

      expect(vmh.used_cores).to eq(used_cores + slice.cores)
      expect(vmh.used_hugepages_1g).to eq(used_memory + slice.total_memory_gib)

      # Create a burstable VM in a slice
      vm_b1 = create_vm_from_size("burstable-1", "arm64")
      described_class.allocate(vm_b1, [{"size_gib" => 20, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 20, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}])
      vmh.reload
      vm_b1.reload

      # Verify everything
      expect(vm_b1.vcpus).to eq(1)
      expect(vm_b1.cores).to eq(0)
      expect(vm_b1.memory_gib).to eq(1)
      slice_b = vm_b1.vm_host_slice
      slice_b.update(enabled: true) # we don't have a proc to do that
      expect(slice_b).not_to be_nil
      expect(slice_b.cores).to eq(2)
      expect(slice_b.total_memory_gib).to eq(6)
      expect(slice_b.total_cpu_percent).to eq(200)
      expect(slice_b.used_cpu_percent).to eq(50)
      expect(slice_b.used_memory_gib).to eq(1)

      expect(vmh.used_cores).to eq(used_cores + slice.cores + slice_b.cores)
      expect(vmh.used_hugepages_1g).to eq(used_memory + slice.total_memory_gib + slice_b.total_memory_gib)

      # Create a second burstable VM in a slice. It should go to the same slice
      vm_b2 = create_vm_from_size("burstable-2", "arm64")
      described_class.allocate(vm_b2, [{"size_gib" => 20, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false},
        {"size_gib" => 20, "use_bdev_ubi" => false, "encrypted" => true, "boot" => false}])
      vmh.reload
      vm_b2.reload
      slice_b.reload

      # Verify everything
      expect(vm_b2.vcpus).to eq(2)
      expect(vm_b2.cores).to eq(0)
      expect(vm_b2.memory_gib).to eq(3)
      expect(vm_b2.vm_host_slice.id).to eq(slice_b.id)
      expect(slice_b.used_cpu_percent).to eq(150)
      expect(slice_b.used_memory_gib).to eq(4)

      # No change at the host level
      expect(vmh.used_cores).to eq(used_cores + slice.cores + slice_b.cores)
      expect(vmh.used_hugepages_1g).to eq(used_memory + slice.total_memory_gib + slice_b.total_memory_gib)
    end

    it "memory_gib_for_vcpus handles standard family" do
      vm = create_vm
      req = create_req(vm, vol)

      expect(req.memory_gib_for_vcpus(vm.vcpus)).to eq 8
    end

    it "memory_gib_for_vcpus handles arm64" do
      vm = create_vm(family: "standard", arch: "arm64", vcpus: "2")
      req = create_req(vm, vol)

      expect(req.memory_gib_for_vcpus(vm.vcpus)).to eq 6
    end

    it "select_cpuset fails if not enough cpus" do
      vm = create_vm
      req = create_req(vm, vol)
      al = Scheduling::Allocator::VmHostSliceAllocation.new(nil, req, nil)

      vh = VmHost.first
      expect { al.select_cpuset(vh.id, 24, threads_per_core: 2) }.to raise_error "failed to allocate cpus"
    end

    it "select_cpuset picks the lowest free cpu numbers when the host has no numa data" do
      vm = create_vm
      req = create_req(vm, vol)
      al = Scheduling::Allocator::VmHostSliceAllocation.new(nil, req, nil)

      vh = VmHost.first
      expect(al.select_cpuset(vh.id, 4, threads_per_core: 2)).to eq([2, 3, 4, 5])
    end

    it "select_cpuset chooses the best fitting numa node" do
      vm = create_vm
      req = create_req(vm, vol)
      al = Scheduling::Allocator::VmHostSliceAllocation.new(nil, req, nil)

      vh = VmHost.first
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 2..6).update(numa_node: 0) # 5 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 7..10).update(numa_node: 1) # 4 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 11..16).update(numa_node: 2) # 6 free cpus

      expect(al.select_cpuset(vh.id, 4, threads_per_core: 2)).to eq([7, 8, 9, 10])
    end

    it "select_cpuset spans numa nodes when no single node has enough free cpus" do
      vm = create_vm
      req = create_req(vm, vol)
      al = Scheduling::Allocator::VmHostSliceAllocation.new(nil, req, nil)

      vh = VmHost.first
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 2..4).update(numa_node: 0)
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 5..7).update(numa_node: 1)
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 8..10).update(numa_node: 2)
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 11..13).update(numa_node: 3)
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 14..16).update(numa_node: 4)

      expect(al.select_cpuset(vh.id, 6, threads_per_core: 2)).to eq([2, 3, 4, 5, 6, 7])
    end

    it "select_cpuset prefers the given numa node if it has enough free cpus" do
      vm = create_vm
      req = create_req(vm, vol)
      al = Scheduling::Allocator::VmHostSliceAllocation.new(nil, req, nil)

      vh = VmHost.first
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 2..6).update(numa_node: 0) # 5 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 7..10).update(numa_node: 1) # 4 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 11..16).update(numa_node: 2) # 6 free cpus

      expect(al.select_cpuset(vh.id, 4, threads_per_core: 2, numa_node: 2)).to eq([11, 12, 13, 14])
      expect(al.select_cpuset(vh.id, 6, threads_per_core: 2, numa_node: 0)).to eq([11, 12, 13, 14, 15, 16])
    end

    describe "on a host numbering the hyperthreads of core N as cpus N and N + 8" do
      let(:vh) { VmHost.first }
      let(:al) { Scheduling::Allocator::VmHostSliceAllocation.new(nil, create_req(create_vm, vol), nil) }

      before do
        VmHostCpu.where(vm_host_id: vh.id).update(core_number: Sequel.function(:mod, :cpu_number, 8))
        # The host's 17th cpu is a core of its own.
        VmHostCpu.where(vm_host_id: vh.id, cpu_number: 16).update(core_number: 8)
      end

      it "select_cpuset picks whole cores, skipping the cores of the io cpus" do
        expect(al.select_cpuset(vh.id, 4, threads_per_core: 2)).to eq([2, 10, 3, 11])
      end

      it "select_cpuset skips cores that a slice already uses" do
        Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: [2], memory_gib: 4)
        expect(al.select_cpuset(vh.id, 2, threads_per_core: 2)).to eq([3, 11])
      end

      it "select_cpuset falls back to free cpus of partly used cores when no whole core is free" do
        Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: [2, 3, 4, 5, 6, 7, 16], memory_gib: 4)
        expect(al.select_cpuset(vh.id, 2, threads_per_core: 2)).to eq([8, 9])
      end

      it "allocates a slice on a whole core" do
        vm = create_vm(vcpus: 2, memory_gib: 8)
        create_storage_volumes(vm, vol)
        Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first.update(vm)
        expect(vm.vm_host_slice.allowed_cpus_cgroup).to eq("2,10")
      end
    end

    it "allocates a slice with the memory of the vm and cpus on the numa node of its gpus" do
      vh = VmHost.first
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 2..8).update(numa_node: 0) # 7 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 9..16).update(numa_node: 1) # 8 free cpus
      PciDevice.create(vm_host_id: vh.id, slot: "01:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 1, iommu_group: 3)

      vm = create_vm(vcpus: 2, memory_gib: 16)
      create_storage_volumes(vm, vol)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true, gpu_count: 1)).first
      expect { al.update(vm) }.to change { vh.reload.used_hugepages_1g }.by(16)

      slice = vm.vm_host_slice
      expect(slice.total_memory_gib).to eq(16)
      expect(slice.allowed_cpus_cgroup).to eq("9-10")
      expect(vm.pci_devices.map(&:numa_node)).to eq([1])
    end

    it "GpuAllocation#numa_node is nil if the gpus span numa nodes" do
      vh = VmHost.first
      PciDevice.create(vm_host_id: vh.id, slot: "01:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: 3)
      PciDevice.create(vm_host_id: vh.id, slot: "02:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 1, iommu_group: 4)
      candidate_host = {vm_host_id: vh.id, num_gpus: 2, available_gpus: 2, use_gpu_partition: false,
                        available_iommu_groups: [{"iommu_group" => 3, "numa_node" => 0}, {"iommu_group" => 4, "numa_node" => 1}]}

      expect(Al::GpuAllocation.new(candidate_host, create_req(vm, vol, gpu_count: 2)).numa_node).to be_nil
      expect(Al::GpuAllocation.new(candidate_host, create_req(vm, vol, gpu_count: 1)).numa_node).to eq(0)
    end

    it "GpuAllocation is vnuma only for a vnuma vm with all gpus of the host, on the numa nodes of the gpus" do
      vh = VmHost.first
      vm = create_vm
      candidate_host = {vm_host_id: vh.id, num_gpus: 4, available_gpus: 4, use_gpu_partition: false,
                        available_iommu_groups: [1, 1, 0, 0].map.with_index(3) { |numa_node, iommu_group| {"iommu_group" => iommu_group, "numa_node" => numa_node} }}
      vnuma_req = ->(gpu_count) { create_req(vm, vol, gpu_count:).tap { it.vnuma = true } }

      all_gpus = Al::GpuAllocation.new(candidate_host, vnuma_req.call(4))
      expect(all_gpus.vnuma).to be true
      expect(all_gpus.numa_nodes).to eq([1, 0])
      expect(Al::GpuAllocation.new(candidate_host, vnuma_req.call(2)).vnuma).to be false
      expect(Al::GpuAllocation.new(candidate_host, create_req(vm, vol, gpu_count: 4)).vnuma).to be false
    end

    describe "with vnuma, on a host of the vm's project with cores 0-3 on numa node 0 and cores 4-7 on numa node 1, core N being cpus 2N and 2N + 1" do
      let(:vh) { VmHost.first }
      let(:project) { Project.create(name: "vnuma") }

      before do
        vh.update(project_id: project.id)
        VmHostCpu.where(vm_host_id: vh.id).update(core_number: Sequel[:cpu_number] / 2)
        VmHostCpu.where(vm_host_id: vh.id, core_number: 0..3).update(numa_node: 0)
        VmHostCpu.where(vm_host_id: vh.id, core_number: 4..7).update(numa_node: 1)
      end

      def add_gpus(*numa_nodes)
        numa_nodes.each.with_index(3) do |numa_node, iommu_group|
          PciDevice.create(vm_host_id: vh.id, slot: "0#{iommu_group}:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node:, iommu_group:)
        end
      end

      def vnuma_allocations(vm, gpu_count)
        create_storage_volumes(vm, vol)
        req = create_req(vm, vol, use_slices: true, gpu_count:, project_id: project.id)
        req.vnuma = true
        Al::Allocation.ranked_allocations(req)
      end

      def take_cpus(*cpus)
        Prog::Vm::VmHostSliceNexus.assemble_with_host("sl1", vh, family: "standard", allowed_cpus: cpus, memory_gib: 4)
      end

      it "takes the same number of whole cores from each numa node of the gpus of a vm with all gpus of the host" do
        add_gpus(0, 1)
        vm = create_vm(project_id: project.id, vcpus: 12, memory_gib: 24)
        vnuma_allocations(vm, 2).first.update(vm)
        expect(vm.vm_host_slice.allowed_cpus_cgroup).to eq("2-13")
        expect(vm.pci_devices.map(&:numa_node)).to contain_exactly(0, 1)
      end

      it "takes the cores of a vm with some of the gpus of the host as without vnuma, from another node if need be" do
        add_gpus(0, 0, 1)
        take_cpus(9, 11, 13, 15)
        vm = create_vm(project_id: project.id, vcpus: 4, memory_gib: 16)
        vnuma_allocations(vm, 1).first.update(vm)
        expect(vm.vm_host_slice.allowed_cpus_cgroup).to eq("2-5")
        expect(vm.pci_devices.map(&:numa_node)).to eq([1])
      end

      it "skips a host with a numa node that lacks free whole cores for its share, rather than take cores elsewhere" do
        add_gpus(0, 1)
        take_cpus(9, 11, 13, 15)
        vm = create_vm(project_id: project.id, vcpus: 12, memory_gib: 24)
        expect(vnuma_allocations(vm, 2)).to be_empty
      end

      it "fails if the cores of a numa node were taken after the host was ranked" do
        add_gpus(0, 1)
        vm = create_vm(project_id: project.id, vcpus: 12, memory_gib: 24)
        allocation = vnuma_allocations(vm, 2).first
        take_cpus(9, 11, 13, 15)
        expect { allocation.update(vm) }.to raise_error "failed to allocate cpus"
      end
    end

    it "keeps a slice's cpuset within a single numa node when allocating" do
      vh = VmHost.first
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 2..9).update(numa_node: 0) # 8 free cpus
      VmHostCpu.where(vm_host_id: vh.id, cpu_number: 10..16).update(numa_node: 1) # 7 free cpus

      vm = create_vm(vcpus: 4, memory_gib: 16, cpu_percent_limit: 400)
      al = Al::Allocation.ranked_allocations(create_req(vm, vol, use_slices: true)).first
      al.update(vm)
      vh.reload

      slice = vm.vm_host_slice
      expect(slice).not_to be_nil
      expect(slice.allowed_cpus_cgroup).to eq("10-13")
    end
  end

  describe "#allocate_spdk_installation" do
    it "fails if total weight is zero" do
      si_1 = SpdkInstallation.new(allocation_weight: 0)
      si_2 = SpdkInstallation.new(allocation_weight: 0)

      expect { Al::StorageAllocation.allocate_spdk_installation([si_1, si_2]) }.to raise_error "Total weight of all eligible spdk_installations shouldn't be zero."
    end

    it "chooses the only one if one provided" do
      si_1 = SpdkInstallation.new(allocation_weight: 100) { it.id = SpdkInstallation.generate_uuid }
      expect(Al::StorageAllocation.allocate_spdk_installation([si_1])).to eq(si_1.id)
    end

    it "doesn't return the one with zero weight" do
      si_1 = SpdkInstallation.new(allocation_weight: 0) { it.id = SpdkInstallation.generate_uuid }
      si_2 = SpdkInstallation.new(allocation_weight: 100) { it.id = SpdkInstallation.generate_uuid }
      expect(Al::StorageAllocation.allocate_spdk_installation([si_1, si_2])).to eq(si_2.id)
    end
  end

  describe "#allocate_vhost_block_backend" do
    it "fails if total weight is zero" do
      vbb_1 = VhostBlockBackend.new(allocation_weight: 0)
      vbb_2 = VhostBlockBackend.new(allocation_weight: 0)

      expect { Al::StorageAllocation.allocate_vhost_block_backend([vbb_1, vbb_2]) }.to raise_error "Total weight of all eligible vhost_block_backends shouldn't be zero."
    end

    it "chooses the only one if one provided" do
      vbb_1 = VhostBlockBackend.new(allocation_weight: 100) { it.id = VhostBlockBackend.generate_uuid }
      expect(Al::StorageAllocation.allocate_vhost_block_backend([vbb_1])).to eq(vbb_1.id)
    end

    it "doesn't return the one with zero weight" do
      vbb_1 = VhostBlockBackend.new(allocation_weight: 0) { it.id = VhostBlockBackend.generate_uuid }
      vbb_2 = VhostBlockBackend.new(allocation_weight: 100) { it.id = VhostBlockBackend.generate_uuid }
      expect(Al::StorageAllocation.allocate_vhost_block_backend([vbb_1, vbb_2])).to eq(vbb_2.id)
    end

    it "filters backends by min_version" do
      vbb_1 = create_vhost_block_backend(allocation_weight: 100, version: "v0.3.0")
      vbb_2 = create_vhost_block_backend(allocation_weight: 1, version: "v0.4.0")
      vbb_3 = create_vhost_block_backend(allocation_weight: 100, version: "v0.1.7")
      expect(Al::StorageAllocation.allocate_vhost_block_backend([vbb_1, vbb_2, vbb_3], min_version: 400)).to eq(vbb_2.id)
    end

    it "fails if no backends meet min_version" do
      vbb_1 = create_vhost_block_backend(allocation_weight: 100, version: "v0.3.0")
      expect { Al::StorageAllocation.allocate_vhost_block_backend([vbb_1], min_version: 400) }.to raise_error "Total weight of all eligible vhost_block_backends shouldn't be zero."
    end
  end
end

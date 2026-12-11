# frozen_string_literal: true

require_relative "../../../model/spec_helper"
require "netaddr"

RSpec.describe Prog::Vm::Metal::Nexus do
  subject(:nx) {
    described_class.new(vm.strand).tap {
      it.instance_variable_set(:@vm, vm)
      it.instance_variable_set(:@host, vm_host)
    }
  }

  let(:st) { vm.strand }
  let(:vm_host) { create_vm_host(used_cores: 2, total_hugepages_1g: 375, used_hugepages_1g: 16) }
  let(:sshable) { vm_host.sshable }
  let(:vm) {
    vm = Vm.create_with_id(
      "2464de61-7501-8374-9ab0-416caebe31da",
      name: "dummy-vm",
      unix_user: "ubi",
      public_key: "ssh key",
      boot_image: "ubuntu-jammy",
      family: "standard",
      cores: 1,
      vcpus: 2,
      cpu_percent_limit: 200,
      cpu_burst_percent_limit: 0,
      memory_gib: 8,
      arch: "x64",
      location_id: Location::HETZNER_FSN1_ID,
      created_at: Time.now,
      project_id: project.id,
      vm_host_id: vm_host.id,
    )
    Strand.create_with_id(vm, prog: "Vm::Metal::Nexus", label: "start")
    vm
  }
  let(:project) { Project.create(name: "default") }
  let(:private_subnet) {
    PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64",
      net4: "1.1.1.0/26", state: "waiting", project_id: project.id)
  }
  let(:nic) {
    Nic.create(private_subnet_id: private_subnet.id,
      private_ipv6: "fd10:9b0b:6b4b:8fbb:abc::",
      private_ipv4: "10.0.0.1",
      mac: "00:00:00:00:00:00",
      encryption_key: "0x736f6d655f656e6372797074696f6e5f6b6579",
      name: "default-nic",
      state: "active")
  }

  def create_load_balancer
    lb = LoadBalancer.create(name: "test-lb", private_subnet_id: private_subnet.id, project_id: project.id, health_check_endpoint: "/up")
    LoadBalancerVm.create(load_balancer_id: lb.id, vm_id: vm.id)
    lb
  end

  def create_stale_kek_volume(disk_index: 0)
    sd = StorageDevice.create(name: "nvme#{disk_index}", total_storage_gib: 100, available_storage_gib: 50)
    kek = StorageKeyEncryptionKey.create(
      algorithm: "aes-256-gcm", key: "k", init_vector: "iv", auth_data: "ad",
      created_at: Time.now - (800 * 24 * 60 * 60), # past the 700-day rotation interval
    )
    VmStorageVolume.create(vm_id: vm.id, boot: disk_index == 0, size_gib: 20, disk_index:,
      storage_device_id: sd.id, key_encryption_key_1_id: kek.id)
  end

  def create_rotate_kek_strand(volume, finished: false)
    strand = Prog::Storage::RotateKek.assemble(volume.id, parent_id: st.id)
    strand.update(exitval: Sequel.pg_jsonb_wrap({"msg" => "rotated"}), lease: Time.now - 60) if finished
    strand
  end

  def add_moving_boot_volume
    source_host = create_vm_host
    source_vm = create_vm(vm_host_id: source_host.id, name: "rss-source-vm")
    sd = StorageDevice.create(vm_host_id: source_host.id, name: "rss-sd", total_storage_gib: 10, available_storage_gib: 10)
    Strand.create_with_id(source_vm, prog: "Vm::Metal::Nexus", label: "stopped_by_admin")
    VhostBlockBackend.create(version: "0.5.1", allocation_weight: 100, vm_host_id: source_host.id)
    source_volume = VmStorageVolume.create(vm_id: source_vm.id, boot: true, size_gib: 5, disk_index: 0, storage_device_id: sd.id,
      key_encryption_key_1_id: StorageKeyEncryptionKey.create_random(auth_data: "rss-src").id)
    rss = Prog::Storage::RemoteStorageServer::Nexus.assemble(source_volume.id).subject
    VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, remote_storage_server_id: rss.id)
  end

  describe ".assemble" do
    it "fails if there is no project" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", "0a9a166c-e7e7-4447-ab29-7ea442b5bb0e")
      }.to raise_error RuntimeError, "No existing project"
    end

    it "fails if location doesn't exist" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, location_id: nil)
      }.to raise_error RuntimeError, "No existing location in project"
    end

    it "creates Subnet and Nic if not passed" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id)
      }.to change(PrivateSubnet, :count).from(0).to(1)
        .and change(Nic, :count).from(0).to(1)
    end

    it "creates Nic if only subnet_id is passed" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, private_subnet_id: private_subnet.id)
      }.to change(Nic, :count).from(0).to(1)
      expect(PrivateSubnet.count).to eq(1)
    end

    it "adds the VM to a private subnet if nic_id is passed" do
      expect(Prog::Vnet::SubnetNexus).not_to receive(:assemble)
      expect(Prog::Vnet::NicNexus).not_to receive(:assemble)
      Prog::Vm::Nexus.assemble("some_ssh key", project.id, nic_id: nic.id, location_id: Location::HETZNER_FSN1_ID)
    end

    it "creates with default storage size from vm size" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id)
      expect(st.stack.first["storage_volumes"].first["size_gib"]).to eq(Option::VmSizes.first.storage_size_options.first)
    end

    it "creates with custom storage size if provided" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, storage_volumes: [{size_gib: 40}])
      expect(st.stack.first["storage_volumes"].first["size_gib"]).to eq(40)
    end

    it "sets track_written for a single writeable volume" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, storage_volumes: [{size_gib: 20}])
      expect(st.stack.first["storage_volumes"].first["track_written"]).to be(true)
    end

    it "sets track_written on every writeable volume when there are multiple" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, storage_volumes: [{size_gib: 20}, {size_gib: 10}])
      expect(st.stack.first["storage_volumes"].map { it["track_written"] }).to eq([true, true])
    end

    it "does not set track_written for a read-only volume" do
      create_machine_image_version_metal(project_id: project.id)
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@v1",
        storage_volumes: [{size_gib: 20}, {size_gib: 10, read_only: true}])
      _, rov = st.stack.first["storage_volumes"]
      expect(rov["read_only"]).to be(true)
      expect(rov["track_written"]).to be(false)
    end

    it "preserves an explicitly-provided track_written value" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, storage_volumes: [{size_gib: 20, track_written: false}])
      expect(st.stack.first["storage_volumes"].first["track_written"]).to be(false)
    end

    it "sets hypervisor_id from ch_version" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, ch_version: "53.0")
      expect(st.subject.hypervisor).to eq Hypervisor.first(name: "ch", version: "53.0")
    end

    it "leaves hypervisor_id unset if ch_version is not given" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id)
      expect(st.subject.hypervisor).to be_nil
    end

    it "leaves hypervisor_id unset if ch_version has no matching Hypervisor row" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, ch_version: "0.1")
      expect(st.subject.hypervisor).to be_nil
    end

    it "supports remote_storage_server_id argument, but only if metal vm" do
      vm = create_archive_ready_vm
      source_volume = VmStorageVolume.first(vm_id: vm.id)
      rss = RemoteStorageServer.create(
        source_vm_storage_volume_id: source_volume.id, vm_host_id: vm.vm_host_id,
        psk: "supersecretpsk", psk_identity: "ubiblk-rss", port: 5500,
      )
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, remote_storage_server_id: rss.id)
      expect(st.stack.first["storage_volumes"].first["remote_storage_server_id"]).to eq rss.id

      vm.location.update(provider: "aws")
      expect do
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, remote_storage_server_id: rss.id)
      end.to raise_error(RuntimeError, "Booting from a remote storage server is only supported for metal locations")
    end

    it "sets machine_image_version_id on boot volume when boot_image is name@version" do
      miv = create_machine_image_version_metal(project_id: project.id).machine_image_version
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@v1", storage_volumes: [{size_gib: 20}, {size_gib: 10, read_only: true}])
      vols = st.stack.first["storage_volumes"]
      expect(vols[0]["machine_image_version_id"]).to eq(miv.id)
      expect(vols[1]).not_to have_key("machine_image_version_id")
    end

    it "uses a machine image version supplied by the caller without looking it up by name" do
      miv = create_machine_image_version_metal.machine_image_version
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "ubuntu-noble", storage_volumes: [{size_gib: 20, machine_image_version_id: miv.id}])
      expect(st.stack.first["storage_volumes"].first["machine_image_version_id"]).to eq(miv.id)
    end

    it "fails if machine image name does not exist in project/location" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "missing-mi@v1")
      }.to raise_error(Validation::ValidationFailed) { |e|
        expect(e.details[:machine_image]).to eq("Machine image with name \"missing-mi\" does not exist in the specified project and any of the following locations: eu-central-h1, eu-north-h1")
      }
    end

    it "fails if machine image has no latest version for boot_image name@latest" do
      create_machine_image_version_metal(project_id: project.id)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@latest")
      }.to raise_error(Validation::ValidationFailed) { |e| expect(e.details[:machine_image]).to eq('Version "latest" does not exist for machine image "test-mi"') }
    end

    it "fails if machine image version has no metal record" do
      miv = create_machine_image_version_metal(project_id: project.id).machine_image_version
      miv.metal.destroy
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@v1")
      }.to raise_error(Validation::ValidationFailed) { |e| expect(e.details[:machine_image]).to eq('Machine image version "v1" does not have an active metal version') }
    end

    it "fails if machine image version metal is destroying" do
      miv = create_machine_image_version_metal(project_id: project.id)
      miv.update(status: "destroying")
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@v1")
      }.to raise_error(Validation::ValidationFailed) { |e| expect(e.details[:machine_image]).to eq('Machine image version "v1" does not have an active metal version') }
    end

    it "fails if machine image version size exceeds VM boot disk size" do
      miv = create_machine_image_version_metal(project_id: project.id).machine_image_version
      miv.update(actual_size_mib: 21 * 1024)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "test-mi@v1", storage_volumes: [{size_gib: 20}])
      }.to raise_error(Validation::ValidationFailed) { |e| expect(e.details[:storage_size]).to eq('Machine image "test-mi@v1" requires at least 21 GiB of storage') }
    end

    it "fails if machine image version size exceeds the selected boot disk size for non-default boot_disk_index" do
      miv = create_machine_image_version_metal(project_id: project.id).machine_image_version
      miv.update(actual_size_mib: 21 * 1024)
      expect {
        Prog::Vm::Nexus.assemble(
          "some_ssh key",
          project.id,
          boot_image: "test-mi@v1",
          storage_volumes: [{size_gib: 30}, {size_gib: 20}],
          boot_disk_index: 1,
        )
      }.to raise_error(Validation::ValidationFailed) { |e| expect(e.details[:storage_size]).to eq('Machine image "test-mi@v1" requires at least 21 GiB of storage') }
    end

    it "uses a machine image in hetzner-hel1 if it doesn't exist in hetzner-fsn1" do
      miv = create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_HEL1_ID, name: "some-mi-name", version: "20200202").machine_image_version
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "some-mi-name@20200202", location_id: Location::HETZNER_FSN1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to eq(miv.id)
    end

    it "uses a machine image in hetzner-fsn1 if it doesn't exist in hetzner-hel1" do
      miv = create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "some-mi-name", version: "20200202").machine_image_version
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "some-mi-name@20200202", location_id: Location::HETZNER_HEL1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to eq(miv.id)
    end

    it "uses the primary machine image location if it exists in both primary and fallback locations" do
      miv_primary = create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "some-mi-name", version: "20200202").machine_image_version
      create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_HEL1_ID, name: "some-mi-name", version: "20200202").machine_image_version
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "some-mi-name@20200202", location_id: Location::HETZNER_FSN1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to eq(miv_primary.id)
    end

    it "uses a machine image if a base boot image is requested and boot_image@latest exists in the machine images service project" do
      mi_project = Project.create(name: "machine-images-service-project")
      expect(Config).to receive(:machine_images_service_project_id).at_least(:once).and_return(mi_project.id)
      miv = create_machine_image_version_metal(project_id: mi_project.id, location_id: Location::HETZNER_FSN1_ID, name: "ubuntu-jammy", set_latest_version: true).machine_image_version
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "ubuntu-jammy", location_id: Location::HETZNER_FSN1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to eq(miv.id)
    end

    it "falls back to using boot_image as a BootImage name if machine image lookup fails" do
      mi_project = Project.create(name: "machine-images-service-project")
      expect(Config).to receive(:machine_images_service_project_id).at_least(:once).and_return(mi_project.id)
      emit_args = []
      expect(Clog).to receive(:emit).at_least(:once).and_wrap_original do |m, *args|
        emit_args << args.map(&:dup)
        m.call(*args)
      end
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "ubuntu-jammy", location_id: Location::HETZNER_FSN1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to be_nil
      expect(vm.boot_image).to eq("ubuntu-jammy")
      expect(emit_args).to include([
        "No suitable machine image version found for boot image, falling back to using boot image as BootImage name",
        {
          base_machine_image_version_not_found: {
            boot_image: "ubuntu-jammy",
            location_id: Location::HETZNER_FSN1_ID,
            error: {machine_image: "Machine image with name \"ubuntu-jammy\" does not exist in the specified project and any of the following locations: eu-central-h1, eu-north-h1"},
          },
        },
      ])
    end

    it "falls back to using boot_image as a BootImage name if machine images service project is not configured" do
      expect(Config).to receive(:machine_images_service_project_id).at_least(:once).and_return(nil)
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, boot_image: "ubuntu-jammy", location_id: Location::HETZNER_FSN1_ID).subject
      expect(vm.vm_storage_volumes.first.machine_image_version_id).to be_nil
      expect(vm.boot_image).to eq("ubuntu-jammy")
    end

    it "fails if given nic_id is not valid" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, nic_id: "0a9a166c-e7e7-4447-ab29-7ea442b5bb0e")
      }.to raise_error RuntimeError, "Given nic is not available in the given project or location or is assigned to an existing VM"
    end

    it "fails if given subnet_id is not valid" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, private_subnet_id: "0a9a166c-e7e7-4447-ab29-7ea442b5bb0e")
      }.to raise_error RuntimeError, "Given subnet is not available in the given project"
    end

    it "fails if nic is assigned to a different vm" do
      nic.update(vm_id: vm.id)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, nic_id: nic.id)
      }.to raise_error RuntimeError, "Given nic is not available in the given project or location or is assigned to an existing VM"
    end

    it "fails if nic subnet is in another location" do
      private_subnet.update(location_id: Location::LEASEWEB_WDC02_ID)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, nic_id: nic.id)
      }.to raise_error RuntimeError, "Given nic is not available in the given project or location or is assigned to an existing VM"
    end

    it "fails if subnet of nic belongs to another project" do
      private_subnet.update(project_id: Project.create(name: "project-2").id)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, nic_id: nic.id)
      }.to raise_error RuntimeError, "Given nic is not available in the given project or location or is assigned to an existing VM"
    end

    it "fails if subnet belongs to another project" do
      private_subnet.update(project_id: Project.create(name: "project-2").id)
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id, private_subnet_id: private_subnet.id)
      }.to raise_error RuntimeError, "Given subnet is not available in the given project"
    end

    it "allows if subnet belongs to another project and allow_private_subnet_in_other_project argument is given" do
      private_subnet.update(project_id: Project.create(name: "project-2").id)
      vm = Prog::Vm::Nexus.assemble("some_ssh key", project.id, private_subnet_id: private_subnet.id, allow_private_subnet_in_other_project: true).subject
      expect(vm.private_subnets.map(&:id)).to eq [private_subnet.id]
    end

    it "creates arm64 vm with double core count and 3.2GB memory per core" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, size: "standard-4", arch: "arm64")
      expect(st.subject.vcpus).to eq(4)
      expect(st.subject.memory_gib).to eq(12)
    end

    it "requests as many gpus as specified" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, size: "standard-2", gpu_count: 2)
      expect(st.stack.first["gpu_count"]).to eq(2)
    end

    it "requests no gpus by default" do
      st = Prog::Vm::Nexus.assemble("some_ssh key", project.id, size: "standard-2")
      expect(st.stack.first["gpu_count"]).to eq(0)
    end

    it "gives vnuma to vms of gpu sizes in dedicated locations" do
      dedicated_location_id = Location[name: "us-west-u1-dedicated"].id
      vnuma = ->(size, location_id) { Prog::Vm::Nexus.assemble("some_ssh key", project.id, size:, location_id:).stack.first["vnuma"] }
      expect(vnuma.call("b300-8", dedicated_location_id)).to be(true)
      expect(vnuma.call("standard-2", dedicated_location_id)).to be(false)
      expect(vnuma.call("b300-8", Location::HETZNER_FSN1_ID)).to be(false)
    end

    it "fails if same host is forced and excluded" do
      expect {
        Prog::Vm::Nexus.assemble("some_ssh key", project.id,
          force_host_id: "some-vm-host-id", exclude_host_ids: ["some-vm-host-id"])
      }.to raise_error RuntimeError, "Cannot force and exclude the same host"
    end
  end

  describe ".assemble_with_sshable" do
    it "calls .assemble with generated ssh key" do
      st_id = "eb3dbcb3-2c90-8b74-8fb4-d62a244d7ae5"
      expect(SshKey).to receive(:generate).and_return(instance_double(SshKey, public_key: "public", keypair: "pair"))
      st = Strand.new(id: st_id)
      expect(Prog::Vm::Nexus).to receive(:assemble) do |public_key, project_id, **kwargs|
        expect(public_key).to eq("public")
        expect(project_id).to eq(project.id)
        expect(kwargs[:name]).to be_nil
        expect(kwargs[:size]).to eq("new_size")
      end.and_return(st)
      expect(Sshable).to receive(:create_with_id).with(st, host: "temp_#{st_id}", raw_private_key_1: "pair", unix_user: "rhizome")

      Prog::Vm::Nexus.assemble_with_sshable(project.id, size: "new_size")
    end
  end

  describe ".lookup_machine_image_version" do
    let(:project_id) { Project.create(name: "test").id }
    let(:miv) { create_machine_image_version_metal(project_id:, location_id: Location::HETZNER_FSN1_ID, name: "ubuntu-jammy", set_latest_version: true).machine_image_version }

    it "looks up the machine image version for the VM's location and image" do
      miv
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-jammy", "latest", 10, false)).to eq(miv)
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-jammy", "latest", 10, true)).to eq(miv)
    end

    it "returns nil if is_base_boot_image and the machine image exists but no version is found" do
      MachineImage.create(project_id:, location_id: Location::HETZNER_FSN1_ID, name: "ubuntu-noble", arch: "x64")
      expect(Clog).to receive(:emit).with("No suitable machine image version found for boot image, falling back to using boot image as BootImage name", {
        base_machine_image_version_not_found: {
          boot_image: "ubuntu-noble",
          location_id: Location::HETZNER_FSN1_ID,
          error: {machine_image: "Version \"latest\" does not exist for machine image \"ubuntu-noble\""},
        },
      }).and_call_original
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-noble", "latest", 10, true)).to be_nil
    end

    it "returns nil if is_base_boot_image and the requested version is destroying" do
      miv.metal.update(status: "destroying")
      expect(Clog).to receive(:emit).with("No suitable machine image version found for boot image, falling back to using boot image as BootImage name", {
        base_machine_image_version_not_found: {
          boot_image: "ubuntu-jammy",
          location_id: Location::HETZNER_FSN1_ID,
          error: {machine_image: "Machine image version \"latest\" does not have an active metal version"},
        },
      }).and_call_original
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-jammy", "latest", 10, true)).to be_nil
    end

    it "returns nil if is_base_boot_image and the requested version is still being created" do
      miv.metal.update(status: "creating", archive_size_mib: nil)
      expect(Clog).to receive(:emit).with("No suitable machine image version found for boot image, falling back to using boot image as BootImage name", {
        base_machine_image_version_not_found: {
          boot_image: "ubuntu-jammy",
          location_id: Location::HETZNER_FSN1_ID,
          error: {machine_image: "Machine image version \"latest\" does not have an active metal version"},
        },
      }).and_call_original
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-jammy", "latest", 10, true)).to be_nil
    end

    it "returns nil if is_base_boot_image and the requested version is too large" do
      miv.update(actual_size_mib: 20 * 1024)
      expect(Clog).to receive(:emit).with("No suitable machine image version found for boot image, falling back to using boot image as BootImage name", {
        base_machine_image_version_not_found: {
          boot_image: "ubuntu-jammy",
          location_id: Location::HETZNER_FSN1_ID,
          error: {storage_size: "Machine image \"ubuntu-jammy@latest\" requires at least 20 GiB of storage"},
        },
      }).and_call_original
      expect(Prog::Vm::Nexus.lookup_machine_image_version(project_id, Location::HETZNER_FSN1_ID, "ubuntu-jammy", "latest", 10, true)).to be_nil
    end
  end

  describe "#create_unix_user" do
    it "runs adduser" do
      expect(nx).to receive(:rand).and_return(1111)
      expect(sshable).to receive(:_cmd).with(<<~COMMAND, log: :on_error)
        set -ueo pipefail
        if id #{nx.vm_name} &>/dev/null; then
          procs=$(ps -u #{nx.vm_name} -o pid,comm,args --no-headers) || [ $? -eq 1 ]
          if [ -n "$procs" ]; then
            echo "Terminating "#{nx.vm_name}" processes:"
            echo "$procs"
            sudo pkill -u #{nx.vm_name} || [ $? -eq 1 ]
            sleep 1
          fi
          sudo userdel -r #{nx.vm_name}
        fi
        if getent group #{nx.vm_name} &>/dev/null; then sudo groupdel #{nx.vm_name}; fi
        sudo adduser --disabled-password --gecos '' --home #{nx.vm_home} --uid 1111 #{nx.vm_name}
        # Enable KVM access for VM user
        sudo usermod -a -G kvm #{nx.vm_name}
      COMMAND

      expect { nx.create_unix_user }.to hop("create_billing_record")
    end
  end

  describe "#prep" do
    it "hops to wait_sshable if prep command succeeds" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check prep_#{nx.vm_name}").and_return("Succeeded")
      expect { nx.prep }.to hop("wait_sshable", nap: 3)
        .and change { vm.clean_prep_set?(cached: false) }.from(false).to(true)
        .and change { vm.update_firewall_rules_set?(cached: false) }.from(false).to(true)
      expect(Strand.where(prog: "LearnHypervisor").count).to eq(0)
    end

    [
      {"swap_size_bytes" => nil},
      {"swap_size_bytes" => nil, "hugepages" => false, "hypervisor" => "ch", "ch_version" => "46.0", "firmware_version" => "202311", "runner_metrics" => true},
    ].each do |frame_update|
      it "generates and passes a params json if prep command is not started yet (with frame opts: #{frame_update.inspect})" do
        kek = StorageKeyEncryptionKey.create(algorithm: "aes-256-gcm", key: "key", init_vector: "iv", auth_data: "somedata")
        bi = BootImage.create(name: "my-image", version: "20230303", size_gib: 15, vm_host_id: vm_host.id)
        dev1 = StorageDevice.create(name: "nvme0", total_storage_gib: 1000, available_storage_gib: 500)
        dev2 = StorageDevice.create(name: "DEFAULT", total_storage_gib: 1000, available_storage_gib: 500)
        VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, storage_device_id: dev1.id, key_encryption_key_1_id: kek.id)
        VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 15, disk_index: 1, storage_device_id: dev2.id, boot_image_id: bi.id)

        st.stack = [frame_update]
        vm.ephemeral_net6 = "fe80::/64"
        vm.unix_user = "test_user"
        vm.public_key = "test_ssh_key"
        vm.local_vetho_ip = NetAddr::IPv4Net.parse("169.254.0.0/32")
        private_subnet.update(net4: NetAddr::IPv4Net.parse("10.0.0.0/26"))
        nic.update(vm_id: vm.id, private_ipv6: "fd10:9b0b:6b4b:8fbb::/64", private_ipv4: "10.0.0.3/32", mac: "5a:0f:75:80:c3:64")
        expect(vm.user_nic.private_subnet).to receive(:random_private_ipv6).and_return("fd10:9b0b:6b4b:8fbb::/64")
        PciDevice.create(vm_id: vm.id, vm_host_id: vm_host.id, slot: "01:00.0", device_class: "dc", vendor: "vd", device: "dv", numa_node: 0, iommu_group: 23)
        expect(vm).to receive(:cloud_hypervisor_cpu_topology).and_return(Vm::CloudHypervisorCpuTopo.new(2, 1, 1, 1))

        project.set_ff_vm_public_ssh_keys(["operator_ssh_key"])
        project.set_ff_ipv6_disabled(true)

        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check prep_#{nx.vm_name}").and_return("NotStarted")
        expect(sshable).to receive(:_cmd).with(/sudo -u vm[0-9a-z]+ tee/, stdin: String, log: :on_error) do |**kwargs|
          require "json"
          params = JSON(kwargs.fetch(:stdin))
          expect(params).to include(
            "public_ipv6" => "fd10:9b0b:6b4b:8fbb::/64",
            "unix_user" => "test_user",
            "ssh_public_keys" => ["test_ssh_key", "operator_ssh_key"],
            "ipv6_disabled" => true,
            "max_vcpus" => 2,
            "cpu_topology" => "2:1:1:1",
            "mem_gib" => 8,
            "local_ipv4" => "169.254.0.0/32",
            "nics" => [["fd10:9b0b:6b4b:8fbb::/64", "10.0.0.3/32", nic.ubid_to_tap_name, "5a:0f:75:80:c3:64", "10.0.0.1/26"]],
            "swap_size_bytes" => nil,
            "pci_devices" => [["01:00.0", 23]],
            "slice_name" => "system.slice",
            "cpu_percent_limit" => 200,
            "cpu_burst_percent_limit" => 0,
            **frame_update,
          )
        end
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run prep_vm4hjdwr sudo timeout --kill-after\\=60 300 host/bin/setup-vm prep vm4hjdwr", {stdin: /{"storage":{"vm.*_0":{"key":"key","init_vector":"iv","algorithm":"aes-256-gcm","auth_data":"somedata"}}}/, log: :on_error})

        expect { nx.prep }.to nap(1)
      end
    end

    [false, true].each do |is_shared|
      it "#{is_shared ? "leaves a shared slice to its own strand" : "sets up a dedicated slice in the prep unit"} if prep command is not started yet" do
        slice = VmHostSlice.create(vm_host_id: vm_host.id, is_shared:, name: "standard_#{vm.inhost_name}", family: "standard", cores: 1, total_cpu_percent: 200, used_cpu_percent: 200, total_memory_gib: 8, used_memory_gib: 8)
        (2..3).each { |cpu_number| VmHostCpu.create(vm_host_id: vm_host.id, cpu_number:, io: false, vm_host_slice_id: slice.id) }
        vm.update(vm_host_slice_id: slice.id)
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check prep_#{nx.vm_name}").and_return("Failed")
        expect(nx).to receive(:write_params_json)
        prep_command = if is_shared
          ["host/bin/setup-vm", "prep", nx.vm_name]
        else
          ["sh", "-c", 'host/bin/setup-slice prep "$1" "$2" & slice=$!; host/bin/setup-vm prep "$3" && wait "$slice"', "sh", "standard_#{vm.inhost_name}.slice", "2-3", nx.vm_name]
        end
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run prep_#{nx.vm_name} #{Shellwords.shelljoin(["sudo", "timeout", "--kill-after=60", "300", *prep_command])}", {stdin: String, log: :on_error})

        expect { nx.prep }.to nap(1)
      end
    end

    it "naps if prep command is in progress" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check prep_#{nx.vm_name}").and_return("InProgress")
      expect { nx.prep }.to nap(1)
    end
  end

  describe "#start" do
    let(:storage_volumes) {
      [{
        "size_gib" => 11,
        "boot" => true,
      }]
    }
    let(:service_project) { Project.create(name: "machine-images") }

    before do
      st.stack = [{"storage_volumes" => storage_volumes}]
      allow(Config).to receive(:machine_images_service_project_id).and_return(service_project.id)
    end

    def make_allocatable_host(**args)
      args = {total_cpus: 96, total_cores: 48, used_cores: 2, total_hugepages_1g: 375, used_hugepages_1g: 16, location_id: Location::HETZNER_FSN1_ID, arch: "x64", family: "standard"}.merge(args)
      vmh = create_vm_host(**args)
      BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vmh.id, activated_at: Time.now, size_gib: 3)
      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100)
      create_vhost_block_backend(vm_host_id: vmh.id, version: "v0.4.1", allocation_weight: 100)
      vmh
    end

    def provision_boot_volume(metal: nil)
      make_allocatable_host
      volume = {size_gib: 11, boot: true, encrypted: false, vring_workers: 1}
      volume[:machine_image_version_id] = metal.id if metal
      vm.create_storage_volumes([volume])
      st.stack = [{"storage_volumes" => [volume].map { it.transform_keys(&:to_s) }}]
    end

    it "creates a page if no capacity left and naps" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host")).twice
      vm.created_at = Time.now - 11 * 60
      expect(vm.waiting_for_capacity_set?).to be(false)
      expect { nx.start }.to nap(5)
      expect(vm.reload.waiting_for_capacity_set?).to be(true)
      expect(Page.active.count).to eq(1)
      page = Page.from_tag_parts("NoCapacity", Location[vm.location_id].display_name, vm.arch, vm.family)
      expect(page.resource_id).to be_nil

      # Second run does not generate another page
      vm.created_at = Time.now - 11 * 60
      expect(nx).not_to receive(:incr_waiting_for_capacity)
      expect(Prog::PageNexus).not_to receive(:assemble)
      expect { nx.start }.to nap(5)
      expect(Page.active.count).to eq(1)
    end

    it "waits for capacity without paging if the best eligible hosts are busy, napping briefly only the first time" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::HostsBusy.new("the best eligible hosts are busy")).exactly(3).times
      expect(Clog).to receive(:emit).with("Hosts busy", {hosts_busy: {location: Location[vm.location_id].name, arch: vm.arch, family: vm.family}}).exactly(3).times
      vm.created_at = Time.now + 10
      expect { nx.start }.to nap(1..3)
      expect(vm.reload.waiting_for_capacity_set?).to be(true)

      expect(nx).not_to receive(:incr_waiting_for_capacity)
      vm.created_at = Time.now + 10
      expect { nx.start }.to nap(30)

      vm.created_at = Time.now - 7 * 60 * 60
      expect { nx.start }.to nap(5)
      expect(Page.count).to eq(0)
    end

    it "does not create a page if VM has been waiting less than 10 minutes" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host"))

      vm.created_at = Time.now + 10
      expect { nx.start }.to nap(30)
      expect(Page.active.count).to eq(0)
    end

    it "waits 1 hour before creating a page for github-runners" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host")).twice

      vm.created_at = Time.now - 11 * 60
      vm.location_id = Location[name: "github-runners"].id
      expect { nx.start }.to nap(5)
      expect(Page.count).to eq(0)

      vm.created_at = Time.now - 61 * 60
      expect { nx.start }.to nap(5)
      expect(Page.count).to eq(1)
    end

    it "waits 6 hours before creating a page for standard-60 github-runners" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host")).twice

      vm.vcpus = 60
      vm.created_at = Time.now - 2 * 60 * 60
      vm.location_id = Location[name: "github-runners"].id
      expect { nx.start }.to nap(5)
      expect(Page.count).to eq(0)

      vm.created_at = Time.now - 7 * 60 * 60
      expect { nx.start }.to nap(5)
      expect(Page.count).to eq(1)
    end

    it "naps shorter for VMs that have been waiting longer" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host")).twice

      vm.created_at = Time.now + 10
      expect { nx.start }.to nap(30)

      vm.created_at = Time.now - 600
      expect { nx.start }.to nap(5)
    end

    it "resolves the page if no VM left in the queue after 15 minutes" do
      # First run creates the page
      vm.created_at = Time.now - 11 * 60
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(Scheduling::Allocator::NoSpaceLeft.new("no space left on any eligible host"))
      expect { nx.start }.to nap(5)
      expect(Page.active.count).to eq(1)

      # Second run is able to allocate, but there are still vms in the queue, so we don't resolve the page
      expect(Scheduling::Allocator).to receive(:allocate)
      expect { nx.start }.to hop("create_unix_user")
        .and change { vm.waiting_for_capacity_set?(cached: false) }.from(true).to(false)
      expect(Page.active.count).to eq(1)
      expect(Page.active.first.resolve_set?).to be false

      # Third run is able to allocate and there are no vms left in the queue, but it's not 15 minutes yet, so we don't resolve the page
      expect(Scheduling::Allocator).to receive(:allocate)
      expect { nx.start }.to hop("create_unix_user")
      expect(Page.active.count).to eq(1)
      expect(Page.active.first.resolve_set?).to be false

      # Fourth run is able to allocate and there are no vms left in the queue after 15 minutes, so we resolve the page
      Page.active.first.update(created_at: Time.now - 16 * 60)
      expect(Scheduling::Allocator).to receive(:allocate)
      expect { nx.start }.to hop("create_unix_user")
      expect(Page.active.count).to eq(1)
      expect(Page.active.first.resolve_set?).to be true
    end

    it "schedules the allocation waiting strand when the vm is allocated" do
      waiting_strand = Strand.create(prog: "Test", label: "start", schedule: Time.now + 10000)
      st.stack = [{"storage_volumes" => storage_volumes, "allocated_waiting_strand_id" => waiting_strand.id}]
      expect(Scheduling::Allocator).to receive(:allocate)

      expect { nx.start }.to hop("create_unix_user")
      expect(waiting_strand.reload.schedule).to be_within(10).of(Time.now)
    end

    it "re-raises exceptions other than lack of capacity" do
      expect(Scheduling::Allocator).to receive(:allocate).and_raise(RuntimeError.new("will not allocate because allocating is too mainstream and I'm too cool for that"))
      expect {
        nx.start
      }.to raise_error(RuntimeError, "will not allocate because allocating is too mainstream and I'm too cool for that")
    end

    it "allocates with expected parameters" do
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "allocates with vnuma if the vm was created with it" do
      st.stack = [{"storage_volumes" => storage_volumes, "vnuma" => true}]
      expect(Scheduling::Allocator).to receive(:allocate).with(vm, storage_volumes, hash_including(vnuma: true))
      expect { nx.start }.to hop("create_unix_user")
    end

    it "requires an ubuntu-24.04+ or debian-13+ host when allocating a vm with a pinned CloudHypervisor version" do
      st.stack = [{
        "ch_version" => "53.0",
        "storage_volumes" => storage_volumes,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: ["ubuntu-24.04", "ubuntu-26.04", "debian-13"],
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "registers the wait deadline with page: false for a customer machine image vm" do
      metal = create_machine_image_version_metal
      expect(metal.machine_image_version.machine_image.project_id).not_to eq(service_project.id)
      provision_boot_volume(metal:)

      expect { nx.start }.to hop("create_unix_user")
      expect(st.stack.first["deadline_page"]).to be false
    end

    it "registers the wait deadline with page: true for a base image vm" do
      metal = create_machine_image_version_metal(project_id: service_project.id)
      provision_boot_volume(metal:)

      expect { nx.start }.to hop("create_unix_user")
      expect(st.stack.first["deadline_page"]).to be true
    end

    it "registers the wait deadline with page: true when the vm does not boot from a machine image" do
      provision_boot_volume

      expect { nx.start }.to hop("create_unix_user")
      expect(st.stack.first["deadline_page"]).to be true
    end

    it "considers only the github-runners location for github-runners" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "considers also the hetzner-fsn1 location for github-runners in e2e" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      expect(Config).to receive(:is_e2e).and_return(true)
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID, Location::HETZNER_FSN1_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "considers standard family for burstable virtual machines" do
      vm.family = "burstable"
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "considers filtered locations for runners if set for the installation" do
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, created_at: Time.now - 8 * 24 * 60 * 60, allocator_preferences: {"location_filter" => [Location::GITHUB_RUNNERS_ID, Location::LEASEWEB_WDC02_ID]})
      GithubRunner.create(vm_id: vm.id, location_id: vm.location_id, repository_name: "ubicloud/test", label: "ubicloud", installation_id: installation.id)
      vm.location_id = Location::GITHUB_RUNNERS_ID

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID, Location::LEASEWEB_WDC02_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "considers preferred locations for runners if set for the installation" do
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, created_at: Time.now - 8 * 24 * 60 * 60, allocator_preferences: {
        "location_filter" => [Location::GITHUB_RUNNERS_ID, Location::HETZNER_FSN1_ID, Location::HETZNER_HEL1_ID, Location::LEASEWEB_WDC02_ID],
        "location_preference" => [Location::LEASEWEB_WDC02_ID],
      })
      GithubRunner.create(vm_id: vm.id, location_id: vm.location_id, repository_name: "ubicloud/test", label: "ubicloud", installation_id: installation.id)
      vm.location_id = Location::GITHUB_RUNNERS_ID

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID, Location::HETZNER_FSN1_ID, Location::HETZNER_HEL1_ID, Location::LEASEWEB_WDC02_ID],
        location_preference: [Location::LEASEWEB_WDC02_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "excludes hosts for runners if set for the installation" do
      excluded_host_id = VmHost.generate_uuid
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"host_exclusion_filter" => [excluded_host_id]})
      GithubRunner.create(vm_id: vm.id, location_id: vm.location_id, repository_name: "ubicloud/test", label: "ubicloud", installation_id: installation.id)
      vm.location_id = Location::GITHUB_RUNNERS_ID

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [excluded_host_id],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "prefers server models for runners if set for the installation" do
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"server_model_preference" => ["AX162-R"]})
      GithubRunner.create(vm_id: vm.id, location_id: vm.location_id, repository_name: "ubicloud/test", label: "ubicloud", installation_id: installation.id)
      vm.location_id = Location::GITHUB_RUNNERS_ID

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: ["AX162-R"],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "combines installation host exclusions with the caller-provided exclude_host_ids" do
      excluded_host_id = VmHost.generate_uuid
      called_host_id = VmHost.generate_uuid
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"host_exclusion_filter" => [excluded_host_id]})
      GithubRunner.create(vm_id: vm.id, location_id: vm.location_id, repository_name: "ubicloud/test", label: "ubicloud", installation_id: installation.id)
      vm.location_id = Location::GITHUB_RUNNERS_ID
      st.stack = [{"storage_volumes" => storage_volumes, "exclude_host_ids" => [called_host_id]}]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [called_host_id, excluded_host_id],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "considers preferred families for runners if set for the installation" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"family_filter" => ["standard", "premium"]})
      GithubRunner.create(label: "ubicloud", repository_name: "ubicloud/test", installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id)

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard", "premium"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "allows premium family allocation if free runner upgrade runner is enabled" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id)
      GithubRunner.create(label: "ubicloud", repository_name: "ubicloud/test", installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id)
      project.set_ff_free_runner_upgrade_until(Time.now + 5 * 24 * 60 * 60)
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["premium", "standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "do not downgrade the premium runner if it's explicitly requested" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      vm.family = "premium"
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"family_filter" => ["standard", "premium"]})
      GithubRunner.create(label: "ubicloud-premium-30", repository_name: "ubicloud/test", installation_id: installation.id, vm_id: vm.id, location_id: vm.location_id)

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["premium"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "do not upgrade to the premium runner if not allowed" do
      vm.location_id = Location::GITHUB_RUNNERS_ID
      installation = GithubInstallation.create(name: "ubicloud", type: "Organization", installation_id: 123, project_id: project.id, allocator_preferences: {"family_filter" => ["standard", "premium"]})
      runner = Prog::Github::GithubRunnerNexus.assemble(installation, repository_name: "ubicloud/test", label: "ubicloud-standard-2").subject.update(vm_id: vm.id, location_id: vm.location_id)
      runner.incr_not_upgrade_premium
      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::GITHUB_RUNNERS_ID],
        location_preference: [Location::GITHUB_RUNNERS_ID],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "can keep an ip4 address that is assigned before the allocation" do
      st.stack = [{
        "force_host_id" => vm_host.id,
        "keep_ip4" => true,
        "storage_volumes" => storage_volumes,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: [],
        distinct_storage_devices: false,
        host_filter: [vm_host.id],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: [],
        vnuma: false,
        keep_ip4: true,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "can force allocating a host" do
      st.stack = [{
        "force_host_id" => vm_host.id,
        "storage_volumes" => storage_volumes,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: [],
        distinct_storage_devices: false,
        host_filter: [vm_host.id],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: [],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "can exclude hosts" do
      st.stack = [{
        "exclude_host_ids" => [vm_host.id, "another-vm-host-id"],
        "storage_volumes" => storage_volumes,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [vm_host.id, "another-vm-host-id"],
        data_center_exclusion_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "requests distinct storage devices" do
      st.stack = [{
        "distinct_storage_devices" => true,
        "storage_volumes" => storage_volumes,
        "gpu_count" => 0,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: true,
        host_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 0,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end

    it "requests gpus" do
      st.stack = [{
        "gpu_count" => 3,
        "storage_volumes" => storage_volumes,
      }]

      expect(Scheduling::Allocator).to receive(:allocate).with(
        vm, storage_volumes,
        allocation_state_filter: ["accepting"],
        distinct_storage_devices: false,
        host_filter: [],
        host_exclusion_filter: [],
        data_center_exclusion_filter: [],
        location_filter: [Location::HETZNER_FSN1_ID],
        location_preference: [],
        server_model_preference: [],
        gpu_count: 3,
        gpu_device: nil,
        os_filter: nil,
        family_filter: ["standard"],
        vnuma: false,
        keep_ip4: false,
      )
      expect { nx.start }.to hop("create_unix_user")
    end
  end

  describe "#clear_stack_storage_volumes" do
    it "removes storage volume info" do
      st.update(stack: [{"storage_volumes" => [{"size_gib" => 11}]}])
      expect { nx.clear_stack_storage_volumes }.to change { st.reload.stack.first["storage_volumes"] }.from([{"size_gib" => 11}]).to(nil)
    end
  end

  describe "#boots_from_customer_machine_image?" do
    it "is true when the boot volume's machine image belongs to a customer project" do
      metal = create_machine_image_version_metal
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 5, disk_index: 0, machine_image_version_id: metal.id)
      expect(nx.boots_from_customer_machine_image?).to be(true)
    end

    it "is false when the boot volume's machine image belongs to a service project" do
      service_project = Project.create(name: "base-mi")
      allow(Config).to receive(:machine_images_service_project_id).and_return(service_project.id)
      metal = create_machine_image_version_metal(project_id: service_project.id)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 5, disk_index: 0, machine_image_version_id: metal.id)
      expect(nx.boots_from_customer_machine_image?).to be(false)
    end

    it "is false when the boot volume has no machine image" do
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 5, disk_index: 0)
      expect(nx.boots_from_customer_machine_image?).to be(false)
    end
  end

  describe "#wait_sshable" do
    it "naps if not sshable" do
      expect(vm).to receive(:ip4).and_return(NetAddr::IPv4.parse("10.0.0.1"))
      expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5).and_raise Errno::ECONNREFUSED
      expect { nx.wait_sshable }.to nap(1)
    end

    it "hops to wait if sshable and billing record created" do
      vm.update(allocated_at: Time.now - 100)
      adr = Address.create(cidr: "10.0.0.0/24", routed_to_host_id: vm_host.id)
      AssignedVmAddress.create(ip: "10.0.0.1", address_id: adr.id, dst_vm_id: vm.id)
      expect(Socket).to receive(:tcp).with("10.0.0.1", 22, connect_timeout: 0.5)
      expect(Clog).to receive(:emit).with("vm provisioned", instance_of(Array)).and_call_original
      expect { nx.wait_sshable }.to hop("wait")
      expect(vm.reload.display_state).to eq("running")
      expect(vm.provisioned_at).to be_within(10).of(Time.now)
    end

    it "skips a check if ipv4 is not enabled" do
      vm.update(allocated_at: Time.now - 100)
      expect(vm.ip4).to be_nil
      expect(Clog).to receive(:emit).with("vm provisioned", instance_of(Array)).and_call_original
      expect { nx.wait_sshable }.to hop("wait")
      expect(vm.reload.display_state).to eq("running")
      expect(vm.provisioned_at).to be_within(10).of(Time.now)
    end

    it "skips the check for a VM being moved, whose customer may block ssh" do
      vm.update(allocated_at: Time.now - 100)
      adr = Address.create(cidr: "10.0.0.0/24", routed_to_host_id: vm_host.id)
      AssignedVmAddress.create(ip: "10.0.0.1", address_id: adr.id, dst_vm_id: vm.id)
      add_moving_boot_volume
      expect(Socket).not_to receive(:tcp)
      expect(Clog).to receive(:emit).with("vm provisioned", instance_of(Array)).and_call_original
      expect { nx.wait_sshable }.to hop("wait")
      expect(vm.reload.display_state).to eq("running")
      expect(vm.provisioned_at).to be_within(10).of(Time.now)
    end

    it "schedules the waiting strand if the frame has one" do
      vm.update(allocated_at: Time.now - 100)
      waiting_strand = Strand.create(prog: "Test", label: "start", schedule: Time.now + 10000)
      refresh_frame(nx, new_values: {"waiting_strand_id" => waiting_strand.id})

      expect { nx.wait_sshable }.to hop("wait")
      expect(waiting_strand.reload.schedule).to be_within(10).of(Time.now)
    end
  end

  describe "#wait_storage_catchup" do
    before do
      sd = StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, storage_device_id: sd.id)
      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 15, disk_index: 1, storage_device_id: sd.id)
    end

    it "hops to wait when no volume has no machine_image_version_id or remote_storage_server_id" do
      expect { nx.wait_storage_catchup }.to hop("wait")
    end

    it "naps if a volume is not caught up" do
      miv = create_machine_image_version_metal
      vm.vm_storage_volumes_dataset.where(boot: true).update(machine_image_version_id: miv.id)
      payload = {command: "status"}
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo nc -U /var/storage/#{vm.inhost_name}/0/rpc.sock -q 2 -w 2 | head -n 1", stdin: payload.to_json).and_return('{"status": {"stripes": {"fetched": 50, "source": 100}}}')
      expect { nx.wait_storage_catchup }.to nap(30)
    end

    it "clears machine_image_version_id and remote_storage_server_id and hops to wait when volume is caught up" do
      miv = create_machine_image_version_metal
      sv = vm.vm_storage_volumes_dataset.first(boot: false)
      sv.update(machine_image_version_id: miv.id)
      rvm = create_vm(vm_host_id: vm.vm_host_id)
      Strand.create_with_id(rvm, prog: "Vm::Metal::Nexus", label: "stopped_by_admin")
      VhostBlockBackend.create(version: "0.5.1", allocation_weight: 100, vm_host_id: vm.vm_host_id)
      rsv = VmStorageVolume.create(vm_id: rvm.id, boot: false, size_gib: 15, disk_index: 0, storage_device_id: sv.storage_device_id, key_encryption_key_1_id: StorageKeyEncryptionKey.create_random(auth_data: "abcdef1234567890").id)
      rss = Prog::Storage::RemoteStorageServer::Nexus.assemble(rsv.id).subject
      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 15, disk_index: 2, storage_device_id: sv.storage_device_id, remote_storage_server_id: rss.id)
      payload = {command: "status"}
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo nc -U /var/storage/#{vm.inhost_name}/1/rpc.sock -q 2 -w 2 | head -n 1", stdin: payload.to_json).and_return('{"status": {"stripes": {"fetched": 100, "source": 100}}}')
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo nc -U /var/storage/#{vm.inhost_name}/2/rpc.sock -q 2 -w 2 | head -n 1", stdin: payload.to_json).and_return('{"status": {"stripes": {"fetched": 100, "source": 100}}}')
      expect { nx.wait_storage_catchup }.to hop("wait")
        .and change { rss.destroy_set?(cached: false) }.from(false).to(true)
        .and change { vm.vm_storage_volumes_dataset.where(machine_image_version_id: nil).where(remote_storage_server_id: nil).count }.from(1).to(3)
    end

    it "reapplies the IO cap when a boosted base-image volume is caught up" do
      miv = create_machine_image_version_metal
      allow(Config).to receive(:machine_images_service_project_id).and_return(miv.machine_image_version.machine_image.project_id)
      vm.vm_storage_volumes_dataset.where(boot: true).update(machine_image_version_id: miv.id, max_read_mbytes_per_sec: 50)
      payload = {command: "status"}
      expect(vm.vm_host.sshable).to receive(:_cmd).with("sudo nc -U /var/storage/#{vm.inhost_name}/0/rpc.sock -q 2 -w 2 | head -n 1", stdin: payload.to_json).and_return('{"status": {"stripes": {"fetched": 100, "source": 100}}}')
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm apply-storage-io-limits #{vm.inhost_name}")
      expect { nx.wait_storage_catchup }.to hop("wait")
        .and change { vm.vm_storage_volumes_dataset.first(boot: true).machine_image_version_id }.from(miv.id).to(nil)
    end
  end

  describe "#create_billing_record" do
    let(:now) { Time.now }

    it "not create billing records when the project is not billable" do
      project.update(billable: false)
      expect { nx.create_billing_record }.to hop("prep")
      expect(BillingRecord.count).to eq(0)
    end

    it "creates billing records for only vm" do
      expect { nx.create_billing_record }.to hop("prep")
        .and change(BillingRecord, :count).from(0).to(1)
      expect(vm.active_billing_records.first.billing_rate["resource_type"]).to eq("VmVCpu")
    end

    it "creates billing records when storage volumes are present" do
      2.times {
        dev = StorageDevice.create(name: "disk_#{it}", total_storage_gib: it * 1000, available_storage_gib: it * 500)
        VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: it, storage_device_id: dev.id)
      }

      expect { nx.create_billing_record }.to hop("prep")
        .and change(BillingRecord, :count).from(0).to(3)
      expect(vm.active_billing_records.map { it.billing_rate["resource_type"] }.sort).to eq(["VmStorage", "VmStorage", "VmVCpu"])
    end

    it "creates billing records when ip4 is enabled" do
      vm.ip4_enabled = true
      adr = Address.create(cidr: "192.168.1.0/24", routed_to_host_id: vm_host.id)
      AssignedVmAddress.create(ip: "192.168.1.1", address_id: adr.id, dst_vm_id: vm.id)
      expect { nx.create_billing_record }.to hop("prep")
        .and change(BillingRecord, :count).from(0).to(2)
      expect(vm.active_billing_records.map { it.billing_rate["resource_type"] }.sort).to eq(["IPAddress", "VmVCpu"])
    end

    it "creates billing records when gpu is present" do
      vm.location_id = Location[name: "latitude-ai"].id
      PciDevice.create(vm_id: vm.id, vm_host_id: vm_host.id, slot: "01:00.0", iommu_group: 23, device_class: "0302", vendor: "10de", device: "20b5")
      expect { nx.create_billing_record }.to hop("prep")
        .and change(BillingRecord, :count).from(0).to(2)
      expect(vm.active_billing_records.map { it.billing_rate["resource_type"] }.sort).to eq(["Gpu", "VmVCpu"])
    end
  end

  describe "#before_destroy" do
    it "stops billing" do
      adr = Address.create(cidr: "192.168.1.0/24", routed_to_host_id: vm_host.id)
      AssignedVmAddress.create(ip: "192.168.1.1", address_id: adr.id, dst_vm_id: vm.id)

      BillingRecord.create(
        project_id: project.id,
        resource_id: vm.id,
        resource_name: vm.name,
        billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name)["id"],
        amount: vm.vcpus,
      )

      BillingRecord.create(
        project_id: project.id,
        resource_id: vm.assigned_vm_address.id,
        resource_name: vm.assigned_vm_address.ip,
        billing_rate_id: BillingRate.from_resource_properties("IPAddress", "IPv4", vm.location.name)["id"],
        amount: 1,
      )

      expect(vm.active_billing_records).to all(receive(:finalize).and_call_original)
      expect(vm.assigned_vm_address.active_billing_record).to receive(:finalize).and_call_original
      expect(nx).to receive(:log_vm_stats)
      nx.before_destroy
    end

    it "skips stopping billing record if not found" do
      expect(vm.active_billing_records).to be_empty
      expect(vm.assigned_vm_address).to be_nil
      expect(nx).to receive(:log_vm_stats)
      nx.before_destroy
    end

    it "skips stopping billing record if not found for ipv4" do
      adr = Address.create(cidr: "192.168.1.0/24", routed_to_host_id: vm_host.id)
      AssignedVmAddress.create(ip: "192.168.1.1", address_id: adr.id, dst_vm_id: vm.id)
      expect(vm.assigned_vm_address).not_to be_nil
      expect(vm.assigned_vm_address.active_billing_record).to be_nil
      expect(nx).to receive(:log_vm_stats)
      nx.before_destroy
    end
  end

  describe "#wait" do
    it "naps when nothing to do" do
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "cleans the prep daemonizer state and learns the hypervisor when requested" do
      vm.incr_clean_prep
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean prep_#{nx.vm_name}")
      expect(sshable).to receive(:_cmd).with("sudo cat /etc/systemd/system/#{vm.inhost_name}.service").and_return(<<~UNIT)
        [Service]
        ExecStart=/opt/cloud-hypervisor/v53.0/cloud-hypervisor -v --api-socket path=/vm/#{vm.inhost_name}/ch.sock
      UNIT
      expect { nx.wait }.to nap(6 * 60 * 60)
        .and change { vm.clean_prep_set?(cached: false) }.from(true).to(false)
      expect(vm.reload.hypervisor).to eq Hypervisor.first(name: "ch", version: "53.0")
      expect(Strand.where(prog: "LearnHypervisor").count).to eq(0)
    end

    it "leaves the hypervisor to a LearnHypervisor strand if it cannot be determined while cleaning the prep daemonizer state" do
      vm.incr_clean_prep
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean prep_#{nx.vm_name}")
      expect(sshable).to receive(:_cmd).with("sudo cat /etc/systemd/system/#{vm.inhost_name}.service").and_return(<<~UNIT)
        [Service]
        ExecStart=/bin/true
      UNIT
      expect { nx.wait }.to nap(6 * 60 * 60)
        .and change { vm.clean_prep_set?(cached: false) }.from(true).to(false)
      expect(vm.reload.hypervisor).to be_nil
      expect(Strand.where(prog: "LearnHypervisor").select_map(:stack).map { it.first["subject_id"] }).to eq [vm.id]
    end

    it "hops to start_after_host_reboot when needed" do
      vm.incr_start_after_host_reboot
      expect { nx.wait }.to hop("start_after_host_reboot")
    end

    it "hops to reinstall_systemd_units when needed" do
      vm.incr_reinstall_systemd_units
      expect { nx.wait }.to hop("reinstall_systemd_units")
    end

    it "hops to update_firewall_rules when needed" do
      vm.incr_update_firewall_rules
      expect { nx.wait }.to hop("update_firewall_rules")
    end

    it "hops to wait_storage_catchup when storage volume has machine_image_version_id" do
      miv = create_machine_image_version_metal
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, machine_image_version_id: miv.id)
      expect { nx.wait }.to hop("wait_storage_catchup")
    end

    it "hops to wait_storage_catchup when storage volume has remote_storage_server_id" do
      add_moving_boot_volume
      expect { nx.wait }.to hop("wait_storage_catchup")
    end

    it "hops to update_firewall_rules before wait_storage_catchup" do
      vm.incr_update_firewall_rules
      miv = create_machine_image_version_metal
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, machine_image_version_id: miv.id)
      expect { nx.wait }.to hop("update_firewall_rules")
    end

    it "hops to restart when needed" do
      vm.incr_restart
      expect { nx.wait }.to hop("restart")
    end

    it "hops to stopped when needed" do
      vm.incr_stop
      expect { nx.wait }.to hop("stopped")
    end

    it "hops to unavailable based on the vm's available status" do
      vm.incr_checkup
      expect(nx).to receive(:available?).and_return(false)
      expect { nx.wait }.to hop("unavailable")
      frame = st.stack[0]
      expect(frame["reason_determined"]).to be false

      vm.incr_checkup
      expect(nx).to receive(:available?).and_return(true)
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "hops to rotate_storage_keys when a storage KEK reaches the rotation interval" do
      create_stale_kek_volume
      expect { nx.wait }.to hop("rotate_storage_keys")
    end
  end

  describe "#rotate_storage_keys" do
    it "starts a RotateKek for each stale volume and hops" do
      vol1 = create_stale_kek_volume(disk_index: 0)
      vol2 = create_stale_kek_volume(disk_index: 1)
      expect { nx.rotate_storage_keys }.to hop("wait_rotate_storage_keys")
      subjects = Strand.where(parent_id: st.id, prog: "Storage::RotateKek").select_map(Sequel.pg_jsonb_op(:stack)[0].get_text("subject_id"))
      expect(subjects).to contain_exactly(vol1.id, vol2.id)
    end
  end

  describe "#wait_rotate_storage_keys" do
    it "reaps a finished rotation and returns to wait" do
      child = create_rotate_kek_strand(create_stale_kek_volume, finished: true)
      expect { nx.wait_rotate_storage_keys }.to hop("wait")
      expect(child).not_to exist
    end

    it "keeps waiting while a rotation is still running" do
      create_rotate_kek_strand(create_stale_kek_volume)
      expect { nx.wait_rotate_storage_keys }.to nap(10)
    end
  end

  describe "#update_firewall_rules" do
    it "pushes firewall rules prog, returning to wait" do
      vm.incr_update_firewall_rules
      expect { nx.update_firewall_rules }.to hop(:update_firewall_rules, "Vnet::Metal::UpdateFirewallRules") { it.strand_update_args[:stack].first["link"] == [st.prog, "wait"] }
      expect(vm.update_firewall_rules_set?(cached: false)).to be false
    end
  end

  describe "#write_params_json" do
    it "passes vnuma from the frame" do
      st.stack = [{"hugepages" => true, "vnuma" => true}]
      expect(vm).to receive(:params_json).with(hugepages: true, vnuma: true).and_return("{}")
      expect(sshable).to receive(:_cmd).with(/sudo -u vm[0-9a-z]+ tee/, stdin: "{}", log: :on_error)
      nx.write_params_json
    end
  end

  describe "#reinstall_systemd_units" do
    it "hops to wait after doing the work" do
      vm.incr_reinstall_systemd_units
      expect(nx).to receive(:write_params_json)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm reinstall-systemd-units #{vm.inhost_name}")
      expect { nx.reinstall_systemd_units }.to hop("wait")
        .and change { vm.reinstall_systemd_units_set?(cached: false) }.from(true).to(false)
    end
  end

  describe "#restart" do
    it "hops to wait after restarting the vm" do
      vm.incr_restart
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm restart #{vm.inhost_name}")
      expect { nx.restart }.to hop("wait")
        .and change { vm.restart_set?(cached: false) }.from(true).to(false)
    end
  end

  describe "#start_after_stop" do
    it "starts VM if start semaphore is set" do
      vm.incr_start
      expect(sshable).to receive(:_cmd).with("sudo systemctl start #{vm.inhost_name}")
      expect { nx.start_after_stop }.to nap(5)
        .and change { vm.start_set?(cached: false) }.from(true).to(false)
    end

    it "hops to wait if vm is available" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect { nx.start_after_stop }.to hop("wait")
    end

    it "naps if vm is not yet available" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect { nx.start_after_stop }.to nap(5)
    end
  end

  describe "#stopped_by_admin" do
    it "naps for 10 years" do
      expect { nx.stopped_by_admin }.to nap(315360000)
    end
  end

  describe "#stopped" do
    it "hops to restart when needed" do
      vm.incr_restart
      expect { nx.stopped }.to hop("restart")
      frame = st.stack[0]
      expect(frame["deadline_target"]).to eq "wait"
      expect(Time.new(frame["deadline_at"])).to be_within(10).of(Time.now + 300)
    end

    it "stops the vm and hops to stopped_by_admin with admin_stop semaphore" do
      vm.incr_admin_stop
      vm.incr_stop
      vm.incr_stopping
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{vm.inhost_name}")
      expect { nx.stopped }.to hop("stopped_by_admin")
        .and change { vm.admin_stop_set?(cached: false) }.from(true).to(false)
        .and change { vm.stop_set?(cached: false) }.from(true).to(false)
        .and change { vm.stopping_set?(cached: false) }.from(true).to(false)
    end

    it "decrements stop semaphore with stop and stopping semaphores" do
      vm.incr_stop
      vm.incr_stopping
      expect { nx.stopped }.to nap(0)
        .and change { vm.stop_set?(cached: false) }.from(true).to(false)
        .and not_change { vm.stopping_set?(cached: false) }
    end

    it "naps if not running with stop semaphore" do
      vm.incr_stop
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect { nx.stopped }.to nap(0)
        .and change { vm.stop_set?(cached: false) }.from(true).to(false)
    end

    it "does a soft stop if running with stop semaphore" do
      vm.incr_stop
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/stop-vm #{vm.inhost_name}")
      expect { nx.stopped }.to nap(10)
        .and change { vm.stop_set?(cached: false) }.from(true).to(false)
        .and change { vm.stopping_set?(cached: false) }.from(false).to(true)
    end

    it "decrements stopping semaphore when stopping semaphore if vm not running" do
      vm.incr_stopping
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect { nx.stopped }.to nap(0)
        .and change { vm.stopping_set?(cached: false) }.from(true).to(false)
    end

    it "attempts nice shutdown with stopping semaphore and vm is running" do
      vm.incr_stopping
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect(sshable).to receive(:_cmd).with("sudo host/bin/stop-vm vm4hjdwr").and_return("")
      expect { nx.stopped }.to nap(10)
    end

    it "does hard stop with stopping semaphore and vm is running when stopping was set over 1 minute ago" do
      Semaphore.create(name: "stopping", strand_id: st.id) do |sem|
        sem.id = UBID.generate_from_time(UBID::TYPE_SEMAPHORE, Time.now - 65).to_uuid
      end
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{vm.inhost_name}").and_return("")
      expect { nx.stopped }.to nap(0)
    end

    it "hops to start_after_stop when needed" do
      vm.incr_start
      expect { nx.stopped }.to hop("start_after_stop")
      frame = st.stack[0]
      expect(frame["deadline_target"]).to eq "wait"
      expect(Time.new(frame["deadline_at"])).to be_within(10).of(Time.now + 300)
    end

    it "does not stop if already stopped" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect { nx.stopped }.to nap(5 * 60)
    end

    it "hops to wait if available" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect { nx.stopped }.to hop("wait")
    end

    it "hops to stopped_by_admin without decrementing prepare_to_move once stopped normally, even if user has requested start or restart" do
      vm.incr_prepare_to_move
      vm.incr_start
      vm.incr_restart
      expect { nx.stopped }.to hop("stopped_by_admin")
        .and not_change { vm.prepare_to_move_set?(cached: false) }
    end
  end

  describe "#unavailable" do
    it "hops to start_after_host_reboot when needed" do
      vm.incr_start_after_host_reboot
      expect { nx.unavailable }.to hop("start_after_host_reboot")
        .and change { vm.checkup_set?(cached: false) }.from(false).to(true)
    end

    it "restarts the VM when needed" do
      vm.incr_restart
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm restart #{vm.inhost_name}")
      expect { nx.unavailable }.to nap(0)
        .and change { vm.restart_set?(cached: false) }.from(true).to(false)
    end

    it "hops to start_after_stop when needed" do
      vm.incr_start
      expect { nx.unavailable }.to hop("start_after_stop")
      frame = st.stack[0]
      expect(frame["deadline_target"]).to eq "wait"
      expect(Time.new(frame["deadline_at"])).to be_within(10).of(Time.now + 300)
    end

    it "hops to stopped when needed" do
      vm.incr_stop
      expect { nx.unavailable }.to hop("stopped")
    end

    it "naps if vm is still unavailable and the reason has been determined" do
      refresh_frame(nx, new_values: {"reason_determined" => true})
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect { nx.unavailable }.to nap(30)
    end

    it "naps if vm is unreachable" do
      refresh_frame(nx, new_values: {"reason_determined" => true})
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_raise(Errno::ECONNRESET)
      expect { nx.unavailable }.to nap(30)
    end

    it "pages and naps if vm is unavailable but vm process is running" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\ninactive\n")
      expect { nx.unavailable }.to nap(30)
        .and change { Page.get(:summary) }.from(nil).to("#{vm.ubid} unavailable but main process running")
      expect(Page.from_tag_parts("VmExit", vm.ubid).resource_id).to eq(vm.id)
      frame = st.stack[0]
      expect(frame["reason_determined"]).to be true
    end

    it "pages and naps if vm is unavailable and systemctl show returns oom-kill" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect(sshable).to receive(:_cmd).with("systemctl show -p Result -p InvocationID --value #{vm.inhost_name}").and_return("oom-kill\nfoo\n")
      expect { nx.unavailable }.to nap(30)
        .and change { Page.get(:summary) }.from(nil).to("#{vm.ubid} stopped unexpectedly (oom-kill)")
      expect(Page.from_tag_parts("VmExit", vm.ubid).resource_id).to eq(vm.id)
      frame = st.stack[0]
      expect(frame["reason_determined"]).to be true
    end

    it "naps without paging if vm is unavailable and systemctl command results in a timeout or connection error" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect(sshable).to receive(:_cmd).with("systemctl show -p Result -p InvocationID --value #{vm.inhost_name}").and_raise(Sshable::SshTimeout.new("", "", "", 1, nil))
      expect { nx.unavailable }.to nap(30)
        .and not_change { Page.count }
      frame = st.stack[0]
      expect(frame.has_key?("reason_determined")).to be false
    end

    it "pages and naps if vm is unavailable and systemctl command results in an error" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect(sshable).to receive(:_cmd).with("systemctl show -p Result -p InvocationID --value #{vm.inhost_name}").and_raise(Sshable::SshError.new("", "", "", 1, nil))
      expect { nx.unavailable }.to nap(30)
        .and change { Page.get(:summary) }.from(nil).to("#{vm.ubid} stopped unexpectedly (unknown)")
      frame = st.stack[0]
      expect(frame["reason_determined"]).to be true
    end

    it "hops to stopped if vm is unavailable and systemctl show returns success" do
      nx.incr_checkup
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect(sshable).to receive(:_cmd).with("systemctl show -p Result -p InvocationID --value #{vm.inhost_name}").and_return("success\nfoo\n")
      expect(Clog).to receive(:emit).with("VM stopped by operator", Hash)
      expect { nx.unavailable }.to hop("stopped")
        .and change(nx, :checkup_set?).from(true).to(false)
    end

    it "hops to stopped if vm is unavailable and systemctl show returns other value and journalctl shows ACPI Shutdown signalled" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("inactive\nactive\n")
      expect(sshable).to receive(:_cmd).with("systemctl show -p Result -p InvocationID --value #{vm.inhost_name}").and_return("other\nfoo\n")
      expect(sshable).to receive(:_cmd).with(<<~END).and_return("ACPI Shutdown signalled\n")
        sudo journalctl _SYSTEMD_INVOCATION_ID=foo -o cat -n 50 --no-pager | \
          grep -m1 -oF \
            -e 'ACPI Shutdown signalled' \
            -e 'vCPU thread panicked' \
            -e 'VCPU generated error' \
            -e 'thread panicked'
      END
      expect(Clog).to receive(:emit).with("VM stopped by guest ACPI shutdown", Hash)
      expect { nx.unavailable }.to hop("stopped")
    end

    it "decrements checkup and hops to wait if vm is available" do
      nx.incr_checkup
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect { nx.unavailable }.to hop("wait")
        .and change(nx, :checkup_set?).from(true).to(false)
    end

    it "resolves page and hops to wait if vm is available" do
      page = Prog::PageNexus.assemble("#{vm.ubid} stopped unexpectedly", ["VmExit", vm.ubid], vm.ubid, resource_id: vm.id).subject
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect { nx.unavailable }.to hop("wait")
        .and change { page.resolve_set?(cached: false) }.from(false).to(true)
    end
  end

  describe "#prevent_destroy" do
    it "registers a deadline and naps while preventing" do
      expect(nx).to receive(:register_deadline)
      expect { nx.prevent_destroy }.to nap(30)
    end
  end

  describe "#destroy" do
    it "prevents destroy if the semaphore set" do
      vm.incr_prevent_destroy
      expect(Clog).to receive(:emit).with("Destroy prevented by the semaphore").and_call_original
      expect { nx.destroy }.to hop("prevent_destroy")
    end

    it "absorbs an already deleted errors as a success" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error).and_raise(
        Sshable::SshError.new("stop", "", "Failed to stop prep_#{nx.vm_name}.service: Unit prep_#{nx.vm_name}.service not loaded.", 1, nil),
      )
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error).and_raise(
        Sshable::SshError.new("stop", "", "Failed to stop #{nx.vm_name} Unit .* not loaded.", 1, nil),
      )
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error).and_raise(
        Sshable::SshError.new("stop", "", "Failed to stop #{nx.vm_name} Unit .* not loaded.", 1, nil),
      )
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      expect { nx.destroy }.to hop("destroy_slice")
    end

    it "raises unexpected prep stop errors" do
      ex = Sshable::SshError.new("stop", "", "unknown error", 1, nil)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error).and_raise(ex)

      expect { nx.destroy }.to raise_error ex
    end

    it "raises unexpected vm stop errors" do
      ex = Sshable::SshError.new("stop", "", "unknown error", 1, nil)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error).and_raise(ex)

      expect { nx.destroy }.to raise_error ex
    end

    it "raises unexpected dnsmasq stop errors" do
      ex = Sshable::SshError.new("stop", "", "unknown error", 1, nil)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error).and_raise(ex)
      expect { nx.destroy }.to raise_error ex
    end

    it "hops when all commands are succeeded" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      expect { nx.destroy }.to hop("destroy_slice")
      expect(vm.display_state).to eq("deleting")
      vm_host.reload
      expect(vm_host.used_cores).to eq(1)
      expect(vm_host.used_hugepages_1g).to eq(8)
    end

    it "updates storage devices" do
      dev = StorageDevice.create(name: "DEFAULT", total_storage_gib: 1000, available_storage_gib: 500)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, storage_device_id: dev.id)

      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      expect { nx.destroy }.to hop("destroy_slice")
        .and change { dev.reload.available_storage_gib }.from(500).to(520)
    end

    it "hops to remove_vm_from_load_balancer if vm is part of a load balancer" do
      expect(vm).to receive(:load_balancer).and_return(instance_double(LoadBalancer)).at_least(:once)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete_keep_net #{nx.vm_name}", log: :on_error)

      expect { nx.destroy }.to hop("remove_vm_from_load_balancer")
    end

    it "detaches from pci devices" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      pci = PciDevice.create(vm_id: vm.id, vm_host_id: vm_host.id, slot: "01:00.0", device_class: "dc", vendor: "vd", device: "dv", numa_node: 0, iommu_group: 3)
      expect(pci.vm).to eq(vm)
      expect { nx.destroy }.to hop("destroy_slice")
      expect(pci.reload.vm).to be_nil
    end

    it "detaches from gpu partition" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete_gpu_partition #{nx.vm_name}")
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      pci = PciDevice.create(vm_host_id: vm_host.id, slot: "01:00.0", device_class: "dc", vendor: "vd", device: "dv", numa_node: 0, iommu_group: 3)
      gp = GpuPartition.create(vm_id: vm.id, vm_host_id: vm_host.id, partition_id: 1, gpu_count: 1)
      DB[:gpu_partitions_pci_devices].insert(gpu_partition_id: gp.id, pci_device_id: pci.id)

      expect { nx.destroy }.to hop("destroy_slice")
        .and change { gp.reload.vm_id }.from(vm.id).to(nil)
    end

    it "updates slice" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      slice = VmHostSlice.create(vm_host_id: vm_host.id, name: "standard", family: "standard", cores: 1, total_cpu_percent: 200, used_cpu_percent: 200, total_memory_gib: 8, used_memory_gib: 8)
      vm.update(vm_host_slice_id: slice.id)

      expect { nx.destroy }.to hop("destroy_slice")
        .and change { [slice.reload.used_cpu_percent, slice.used_memory_gib] }.from([200, 8]).to([0, 0])
    end

    it "fails if VM cores is 0" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop prep_#{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}", timeout: 10, log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop #{nx.vm_name}-dnsmasq", log: :on_error)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete #{nx.vm_name}", log: :on_error)

      vm.cores = 0

      expect { nx.destroy }.to raise_error(RuntimeError, "BUG: Number of cores cannot be zero when VM is runing without a slice")
    end

    it "skips updating host if host is nil" do
      vm.update(vm_host_id: nil)
      expect(nx).to receive(:host).and_return(nil).at_least(:once)

      expect { nx.destroy }.to hop("destroy_slice")
    end

    it "waits for an in-flight KEK rotation before tearing the VM down" do
      create_rotate_kek_strand(create_stale_kek_volume)
      expect { nx.destroy }.to nap(10)
    end

    it "reaps a finished KEK rotation and continues destroying" do
      vm.update(vm_host_id: nil)
      expect(nx).to receive(:host).and_return(nil).at_least(:once)
      child = create_rotate_kek_strand(create_stale_kek_volume, finished: true)
      expect { nx.destroy }.to hop("destroy_slice")
      expect(child).not_to exist
    end
  end

  describe "#destroy_slice" do
    it "#destroy_slice when no slice" do
      expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
      expect(vm.exists?).to be(false)
    end

    [false, true].each do |has_strand|
      it "deletes a dedicated slice on the host and in the database#{", and signals its strand to exit" if has_strand}" do
        vm_host_slice = VmHostSlice.create(vm_host_id: vm_host.id, enabled: true, name: "standard_#{vm.inhost_name}", family: "standard", cores: 1, total_cpu_percent: 200, used_cpu_percent: 0, total_memory_gib: 8, used_memory_gib: 0)
        Strand.create_with_id(vm_host_slice, prog: "Vm::VmHostSliceNexus", label: "wait") if has_strand
        cpu = VmHostCpu.create(vm_host_id: vm_host.id, cpu_number: 2, io: false, vm_host_slice_id: vm_host_slice.id)
        vm.update(vm_host_slice_id: vm_host_slice.id)

        expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-slice delete standard_#{vm.inhost_name}.slice", log: :on_error)
        expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
          .and change { VmHost[vm_host.id].used_cores }.from(2).to(1)
          .and change { VmHost[vm_host.id].used_hugepages_1g }.from(16).to(8)
        expect(vm_host_slice.exists?).to be(false)
        expect(cpu.reload.vm_host_slice_id).to be_nil
        expect(Semaphore.where(strand_id: vm_host_slice.id, name: "destroy").count).to eq(has_strand ? 1 : 0)
        expect(vm.exists?).to be(false)
      end
    end

    it "#destroy_slice with a shared slice" do
      vm_host_slice = VmHostSlice.create(vm_host_id: vm_host.id, enabled: true, is_shared: true, name: "burstable", family: "burstable", cores: 1, total_cpu_percent: 200, used_cpu_percent: 0, total_memory_gib: 8, used_memory_gib: 0)
      Strand.create_with_id(vm_host_slice, prog: "Vm::VmHostSliceNexus", label: "prep")
      vm.update(vm_host_slice_id: vm_host_slice.id)

      expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
      expect(vm_host_slice.reload.enabled).to be(false)
      expect(Semaphore[strand_id: vm_host_slice.id, name: "destroy"]).not_to be_nil
      expect(vm.exists?).to be(false)
    end

    it "skips destroy slice when shared slice already disabled" do
      vm_host_slice = VmHostSlice.create(vm_host_id: vm_host.id, enabled: false, is_shared: true, name: "burstable", family: "burstable", cores: 1, total_cpu_percent: 200, used_cpu_percent: 0, total_memory_gib: 8, used_memory_gib: 0)
      Strand.create_with_id(vm_host_slice, prog: "Vm::VmHostSliceNexus", label: "prep")
      vm.update(vm_host_slice_id: vm_host_slice.id)

      expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
      expect(vm_host_slice.reload.enabled).to be(false)
      expect(Semaphore[strand_id: vm_host_slice.id, name: "destroy"]).to be_nil
      expect(vm.exists?).to be(false)
    end
  end

  describe "#final_clean_up" do
    it "detaches from nic" do
      nic.update(vm_id: vm.id)
      Strand.create_with_id(nic, prog: "Vnet::NicNexus", label: "start")

      expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
        .and change { nic.reload.destroy_set? }.from(false).to(true)
        .and change(nic, :vm_id).from(vm.id).to(nil)
      expect(vm.exists?).to be(false)
    end

    it "does not raise a foreign key violation on destroy because run_command.vm_id cascades" do
      RunCommand.create(vm_id: vm.id, command: "fetch_serial_log")

      expect { nx.destroy_slice }.to exit({"msg" => "vm deleted"})
      expect(vm.exists?).to be(false)
      expect(RunCommand.where(vm_id: vm.id).empty?).to be(true)
    end
  end

  describe "#remove_vm_from_load_balancer" do
    it "hops to wait_vm_removal_from_load_balancer" do
      expect(nx).to receive(:bud).with(Prog::Vnet::LoadBalancerRemoveVm, {"subject_id" => vm.id}, :mark_vm_ports_as_evacuating)
      expect { nx.remove_vm_from_load_balancer }.to hop("wait_vm_removal_from_load_balancer")
    end
  end

  describe "#wait_vm_removal_from_load_balancer" do
    it "naps if vm is not removed" do
      st.update(prog: "Vm::Nexus", label: "wait_vm_removal_from_load_balancer", stack: [{}])
      Strand.create(parent_id: st.id, prog: "Vnet::LoadBalancerRemoveVm", label: "evacuate_vm", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_vm_removal_from_load_balancer }.to nap(10)
    end

    it "hops to destroy_slice if vm is removed" do
      expect(nx).to receive(:reap).and_yield
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-vm delete_net #{vm.inhost_name}")
      expect { nx.wait_vm_removal_from_load_balancer }.to hop("destroy_slice")
    end

    it "handles the case when the vm_host is not set" do
      expect(nx).to receive(:reap).and_yield

      expect(nx).to receive(:host).and_return(nil).at_least(:once)
      expect { nx.wait_vm_removal_from_load_balancer }.to hop("destroy_slice")
    end
  end

  describe "#start_after_host_reboot" do
    it "can start a vm after reboot" do
      kek = StorageKeyEncryptionKey.create(algorithm: "aes-256-gcm", key: "key", init_vector: "iv", auth_data: "somedata")
      dev = StorageDevice.create(name: "nvme0", total_storage_gib: 1000, available_storage_gib: 500)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, storage_device_id: dev.id, key_encryption_key_1_id: kek.id)

      expect(sshable).to receive(:_cmd).with(
        /sudo host\/bin\/setup-vm recreate-unpersisted #{nx.vm_name}/,
        {stdin: /{"storage":{"vm.*_0":{"key":"key","init_vector":"iv","algorithm":"aes-256-gcm","auth_data":"somedata"}}}/},
      )
      expect { nx.start_after_host_reboot }.to hop("wait")
        .and change { vm.update_firewall_rules_set?(cached: false) }.from(false).to(true)
      expect(vm.reload.display_state).to eq("running")
    end

    it "hops to restore_load_balancer if the vm is part of a load balancer" do
      create_load_balancer
      expect(sshable).to receive(:_cmd).with(/sudo host\/bin\/setup-vm recreate-unpersisted #{nx.vm_name}/, {stdin: '{"storage":{}}'})
      expect { nx.start_after_host_reboot }.to hop("restore_load_balancer")
    end

    it "waits for an in-progress storage KEK rotation before recreating the vm" do
      kek1 = StorageKeyEncryptionKey.create(algorithm: "aes-256-gcm", key: "key", init_vector: "iv", auth_data: "somedata")
      kek2 = StorageKeyEncryptionKey.create(algorithm: "aes-256-gcm", key: "key2", init_vector: "iv2", auth_data: "somedata")
      dev = StorageDevice.create(name: "nvme0", total_storage_gib: 1000, available_storage_gib: 500)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, storage_device_id: dev.id, key_encryption_key_1_id: kek1.id, key_encryption_key_2_id: kek2.id)

      expect(sshable).not_to receive(:_cmd)
      expect { nx.start_after_host_reboot }.to nap(5)
    end
  end

  describe "#restore_load_balancer" do
    it "reinstalls the load balancer rules in the recreated network namespace, returning to wait" do
      lb = create_load_balancer
      expect { nx.restore_load_balancer }.to hop(:update_load_balancer, "Vnet::UpdateLoadBalancerNode") { it.strand_update_args[:stack].first.values_at("load_balancer_id", "link") == [lb.id, [st.prog, "wait"]] }
    end

    it "hops to wait if the vm is no longer part of a load balancer" do
      expect { nx.restore_load_balancer }.to hop("wait")
    end
  end

  describe "#available?" do
    it "returns the available status" do
      expect(sshable).to receive(:_cmd).with("systemctl is-active #{vm.inhost_name} #{vm.inhost_name}-dnsmasq").and_return("active\nactive\n")
      expect(nx.available?).to be true
    end

    it "fails when SSH fails" do
      expect(sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("ssh failed", "", "", nil, nil))
      expect(nx.available?).to be false
    end
  end

  describe "#log_vm_stats" do
    it "logs stats" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/vm-stats #{vm.inhost_name}", timeout: 10, log: false).and_return("{\"stats\": \"stats\"}")
      expect(Clog).to receive(:emit).with("VM destroy stats", vm_destroy_stats: {"stats" => "stats", "image_name" => "ubuntu-jammy", "image_version" => nil})
      nx.log_vm_stats
    end

    it "includes the boot image version when the boot volume has one" do
      bi = BootImage.create(name: "github-ubuntu-2604", version: "20261108.1.2", size_gib: 15, vm_host_id: vm_host.id)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, boot_image_id: bi.id)
      expect(sshable).to receive(:_cmd).with("sudo host/bin/vm-stats #{vm.inhost_name}", timeout: 10, log: false).and_return("{\"stats\": \"stats\"}")
      expect(Clog).to receive(:emit).with("VM destroy stats", vm_destroy_stats: {"stats" => "stats", "image_name" => "ubuntu-jammy", "image_version" => "20261108.1.2"})
      nx.log_vm_stats
    end

    it "logs an error when SSH fails" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/vm-stats #{vm.inhost_name}", timeout: 10, log: false).and_raise(Sshable::SshError.new("ssh failed", "", "", nil, nil))
      expect(Clog).to receive(:emit).with("Failed to collect VM destroy stats", failed_vm_destroy_stats: {exception: hash_including(class: "Sshable::SshError")})
      nx.log_vm_stats
    end

    it "logs an error when vm-stats returns bad json" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/vm-stats #{vm.inhost_name}", timeout: 10, log: false).and_return("not a json")
      expect(Clog).to receive(:emit).with("Failed to collect VM destroy stats", failed_vm_destroy_stats: {exception: hash_including(class: "JSON::ParserError")})
      nx.log_vm_stats
    end

    it "skips if the vm doesn't allocated yet" do
      vm.update(vm_host_id: nil)
      expect(nx).to receive(:host).and_return(nil).at_least(:once)
      expect(sshable).not_to receive(:_cmd)
      nx.log_vm_stats
    end
  end
end

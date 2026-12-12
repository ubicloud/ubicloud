# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "vm" do
  let(:user) { create_account }

  let(:project) { user.create_project_with_default_policy("project-1") }

  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }

  let(:vm) do
    vm = Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-1").subject
    vm.update(ephemeral_net6: NetAddr::IPv6Net.parse("2a01:4f8:173:1ed3:aa7c::/79"))
    vm.reload # without reload ephemeral_net6 is string and can't call .network
  end

  let(:vm_wo_permission) { Prog::Vm::Nexus.assemble("dummy-public key", project_wo_permissions.id, name: "dummy-vm-2").subject }

  describe "unauthenticated" do
    it "can not list without login" do
      visit "/vm"

      expect(page.title).to eq("Ubicloud - Login")
    end

    it "can not create without login" do
      visit "/vm/create"

      expect(page.title).to eq("Ubicloud - Login")
    end
  end

  describe "authenticated" do
    before do
      login(user.email)
    end

    describe "list" do
      it "can list no virtual machines" do
        visit "#{project.path}/vm"

        expect(page.title).to eq("Ubicloud - Virtual Machines")
        expect(page).to have_content "No virtual machines"

        click_link "Create Virtual Machine"
        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
      end

      it "can not list virtual machines when does not have permissions" do
        vm
        vm_wo_permission
        visit "#{project.path}/vm"

        expect(page.title).to eq("Ubicloud - Virtual Machines")
        expect(page).to have_content vm.name
        expect(page).to have_no_content vm_wo_permission.name
      end
    end

    describe "create" do
      it "can create new virtual machine" do
        project

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        uncheck "ip4_enabled"
        choose option: "ubuntu-jammy"
        choose option: "standard-4"

        click_button "Create"
        expect(page).to have_flash_error("Validation failed for following fields: storage_size")

        choose option: "standard-2"
        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        vm = Vm.first
        expect(vm.boot_image).to eq("ubuntu-jammy")
        expect(vm.project_id).to eq(project.id)
        expect(vm.private_subnets.first.id).not_to be_nil
        expect(vm.ip4_enabled).to be_falsey

        visit project.path
        expect(page).to have_content("2/32 (6%)")
        vm.update(vcpus: 25)
        page.refresh
        expect(page).to have_content("25/32 (78%)")
        vm.update(vcpus: 31)
        page.refresh
        expect(page).to have_content("31/32 (96%)")
      end

      it "shows 404 page if attempting to create a VM with an invalid location" do
        visit "#{project.path}/vm/create"
        fill_in "Name", with: "dummy-vm"
        choose "Germany"

        Location.where(display_name: "eu-central-h1").destroy
        click_button "Create"
        expect(page.status_code).to eq 404
      end

      it "shows 404 page if attempting to create a VM with an invalid location format" do
        visit "#{project.path}/vm/create"
        fill_in "Name", with: "dummy-vm"
        choose "Germany"

        # Monkey with location id to use non-uuid format
        page.driver.browser.dom.css("[value=\"#{Location::HETZNER_FSN1_UBID}\"]").attr("value", "foo")

        click_button "Create"
        expect(page.status_code).to eq 404
      end

      it "shows vm create page with burstable and location_latitude_fra" do
        project.set_ff_visible_locations ["latitude-fra"]
        visit "#{project.path}/vm/create"
        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
      end

      it "shows expected information on index page" do
        project

        visit "#{project.path}/vm"
        expect(page).to have_content "Get started by creating a new virtual machine."
        click_link "Create Virtual Machine"
        expect(page.title).to eq("Ubicloud - Create Virtual Machine")

        click_button "Create"
        address = Address.create(
          cidr: "1.2.3.0/24",
          routed_to_host_id: create_vm_host.id,
        )
        vm.assigned_vm_address = AssignedVmAddress.new_with_id(
          ip: "1.2.3.4",
          address_id: address.id,
        )
        spdk_installation = SpdkInstallation.create(
          version: "1",
          allocation_weight: 1,
        ) { |obj| obj.id = SpdkInstallation.generate_uuid }
        storage_device = StorageDevice.create(
          name: "t",
          total_storage_gib: 147,
          available_storage_gib: 24,
        )
        storage_volume = VmStorageVolume.new(
          boot: true,
          size_gib: 123,
          disk_index: 1,
          spdk_installation_id: spdk_installation.id,
          storage_device_id: storage_device.id,
        )
        vm.vm_storage_volumes_dataset.destroy
        vm.add_vm_storage_volume(storage_volume)

        visit "#{project.path}/vm"
        page.refresh
        expect(page).to have_content "Create Virtual Machine"
        expect(page).to have_content "123 GB"
        expect(page).to have_content "1.2.3.4"

        click_link vm.name
        expect(page).to have_content "123 GB"
        expect(page.body).to include "auto-refresh hidden"

        vm.this.update(display_state: "running")
        page.refresh
        expect(page.body).not_to include "auto-refresh hidden"

        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Vm:view"])
        storage_volume.update(size_gib: 0)
        vm.assigned_vm_address.destroy
        vm.update(ephemeral_net6: nil)
        visit "#{project.path}/vm"
        expect(page).to have_no_content "Create Virtual Machine"
        expect(page).to have_content "Not assigned yet"

        Nic.dataset.destroy
        vm.destroy
        page.refresh
        expect(page).to have_no_content "New Virtual Machine"
        expect(page).to have_content "You don't have permission to create virtual machines."
      end

      it "can create new virtual machine using registered SSH public key" do
        project.add_ssh_public_key(name: "my-spk", public_key: "a a")

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content("Registered SSH Public Key")
        name = "dummy-vm"
        fill_in "Name", with: name
        select "my-spk"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.id).not_to be_nil
        expect(Vm.first.public_key).to eq "a a"
      end

      it "does not show the Machine Image card when no MI has a published latest version" do
        create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "unpublished", version: "v1")
        visit "#{project.path}/vm/create"
        expect(page).to have_no_field("boot_image", with: "__machine_image", disabled: :all)
        expect(page).to have_no_select("machine_image")
      end

      describe "with a published machine image" do
        let(:miv) { create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "my-image", version: "v1", set_latest_version: true).machine_image_version }

        before do
          miv
        end

        it "shows the Machine Image boot card and machine_image select" do
          visit "#{project.path}/vm/create"
          expect(page).to have_field("boot_image", with: "__machine_image", count: 1, disabled: false)
          expect(page).to have_select("machine_image", with_options: ["my-image@latest"])
        end

        it "scopes the Machine Image card to locations with a published MI" do
          visit "#{project.path}/vm/create"
          expect(page).to have_css("label.form_location_#{Location::HETZNER_FSN1_UBID} input[value=__machine_image]", visible: :all)
          expect(page).to have_no_css("label.form_location_#{Location::HETZNER_HEL1_UBID} input[value=__machine_image]", visible: :all)
        end

        it "excludes other machine images without a latest version" do
          create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, machine_image_store_id: miv.metal.store_id, name: "unpublished", version: "v1")
          visit "#{project.path}/vm/create"
          expect(page).to have_select("machine_image", with_options: ["my-image@latest"])
          expect(page).to have_no_select("machine_image", with_options: ["unpublished@latest"])
        end

        it "is hidden when the user lacks MachineImage:view permission" do
          other_user = create_account("other_user@example.com", with_project: false)
          other_user.add_project(project)
          AccessControlEntry.create(project_id: project.id, subject_id: other_user.id, action_id: ActionType::NAME_MAP["Vm:create"])
          AccessControlEntry.create(project_id: project.id, subject_id: other_user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:view"])
          click_button "Log out"
          login(other_user.email)

          visit "#{project.path}/vm/create"
          expect(page).to have_no_field("boot_image", with: "__machine_image", disabled: :all)
        end

        it "rejects a submission naming an MI the user cannot view" do
          other_user = create_account("other_user@example.com", with_project: false)
          other_user.add_project(project)
          click_button "Log out"

          AccessControlEntry.create(project_id: project.id, subject_id: other_user.id, action_id: ActionType::NAME_MAP["Vm:create"])
          AccessControlEntry.create(project_id: project.id, subject_id: other_user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:view"])

          # When opening the create VM page, the user has MachineImage:view
          # permissions so the MI card is visible.
          mi_view_ace = AccessControlEntry.create(project_id: project.id, subject_id: other_user.id, action_id: ActionType::NAME_MAP["MachineImage:view"])

          login(other_user.email)
          visit "#{project.path}/vm/create"

          fill_in "Name", with: "dummy-vm"
          fill_in "SSH Public Key", with: "a a"
          choose option: Location::HETZNER_FSN1_UBID
          choose option: "__machine_image"
          select "my-image@latest", from: "machine_image"
          choose option: "standard-2"

          # Revoke MachineImage:view before submitting the form.
          mi_view_ace.destroy

          click_button "Create"
          expect(page).to have_flash_error("Validation failed for following fields: machine_image")
          expect(Vm.count).to eq(0)
        end

        it "creates a vm from the picked machine image" do
          visit "#{project.path}/vm/create"
          fill_in "Name", with: "dummy-vm"
          fill_in "SSH Public Key", with: "a a"
          choose option: Location::HETZNER_FSN1_UBID
          choose option: "__machine_image"
          select "my-image@latest", from: "machine_image"
          choose option: "standard-2"
          click_button "Create"

          expect(page).to have_flash_notice("'dummy-vm' will be ready in a few minutes")
          expect(Vm.first.boot_image).to eq("my-image@latest")
        end

        it "shows an actionable inline error when the boot disk is smaller than the machine image" do
          miv.update(actual_size_mib: 100 * 1024)
          visit "#{project.path}/vm/create"
          fill_in "Name", with: "dummy-vm"
          fill_in "SSH Public Key", with: "a a"
          choose option: Location::HETZNER_FSN1_UBID
          choose option: "__machine_image"
          select "my-image@latest", from: "machine_image"
          choose option: "standard-2"
          click_button "Create"

          expect(page).to have_flash_error("Validation failed for following fields: storage_size")
          expect(page).to have_css("#storage_size-error", exact_text: "Machine image \"my-image@latest\" requires at least 100 GiB of storage")
          expect(Vm.count).to eq(0)
        end

        it "ignores machine_image when a base boot image is picked" do
          visit "#{project.path}/vm/create"
          fill_in "Name", with: "dummy-vm"
          fill_in "SSH Public Key", with: "a a"
          choose option: Location::HETZNER_FSN1_UBID
          choose option: "ubuntu-jammy"
          select "my-image@latest", from: "machine_image"
          choose option: "standard-2"
          click_button "Create"

          expect(page).to have_flash_notice("'dummy-vm' will be ready in a few minutes")
          expect(Vm.first.boot_image).to eq("ubuntu-jammy")
        end

        it "rejects the Machine Image card without a machine_image selection" do
          visit "#{project.path}/vm/create"
          fill_in "Name", with: "dummy-vm"
          fill_in "SSH Public Key", with: "a a"
          choose option: Location::HETZNER_FSN1_UBID
          choose option: "__machine_image"
          choose option: "standard-2"
          click_button "Create"

          expect(page).to have_flash_error("Validation failed for following fields: machine_image")
          expect(page).to have_content("Pick a machine image")
          expect(Vm.count).to eq(0)
        end
      end

      it "can create new virtual machine using init script" do
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        fill_in "Init Script", with: "foo bar"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.id).not_to be_nil
        expect(Vm.first.init_script.init_script).to eq "foo bar"
      end

      it "can create new virtual machine with public ipv4" do
        project

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_no_content("Registered SSH Public Key")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        check "ip4_enabled"
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.id).not_to be_nil
        expect(Vm.first.ip4_enabled).to be_truthy
      end

      it "can create new virtual machine in a new private subnet" do
        project

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        find("option[value=new-#{Location::HETZNER_FSN1_UBID}]").select_option
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"
        click_button "Create"
        expect(page).to have_flash_error("empty string provided for parameter new_private_subnet_name")

        fill_in "Private Subnet Name", with: "bad ps name"
        click_button "Create"
        expect(page).to have_flash_error("Validation failed for following fields: new_private_subnet_name")
        expect(page).to have_content("Name must only contain lowercase letters, numbers, and hyphens and have max length 63.")
        fill_in "Private Subnet Name", with: "test-ps-name"
        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.name).to eq "test-ps-name"
      end

      it "can create a virtual machine with gpu" do
        project
        project.set_ff_gpu_vm(true)
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location::HETZNER_FSN1_ID).subject
        pci = PciDevice.new_with_id(
          vm_host_id: vmh.id,
          slot: "01:00.0",
          device_class: "0300",
          vendor: "10de",
          device: "20b5",
          numa_node: nil,
          iommu_group: 0,
        )
        vmh.save_changes
        pci.save_changes

        # Older links allow selecting both GPU and non-GPU options
        visit "#{project.path}/vm/create"

        click_button "Create"
        expect(page).to have_content "GPU"
        expect(page).to have_content "Virginia, US"
        expect(page).to have_content "Burstable"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"
        choose option: "1:20b5"
        expect(page).to have_content "GPU"
        expect(page).to have_content "Virginia, US"
        expect(page).to have_content "Burstable"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)

        pci.update(vm_id: Vm.first.id)
        page.refresh
        expect(page).to have_content "1x NVIDIA A100 80GB PCIe"
      end

      it "handles case where gpu vms are not enabled for the project" do
        project
        visit "#{project.path}/vm"
        click_link "Create GPU Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create GPU Virtual Machine")
        expect(page).to have_content "To request B300 GPUs, please email support@ubicloud.com. The minimum allocation is one machine (8 GPUs). Our current deployments are full, but new machines come online every two months, and we prioritize requests from Y Combinator (YC) companies."
      end

      it "handles case where no gpus are available on create gpu virtual machine page by redirecting" do
        project
        project.set_ff_gpu_vm(true)
        visit "#{project.path}/vm"
        click_link "Create GPU Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_flash_error("Unfortunately, no virtual machines with GPUs are currently available.")
      end

      it "can create a virtual machine with gpu on create gpu virtual machine page" do
        project
        project.set_ff_gpu_vm(true)

        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location::HETZNER_FSN1_ID).subject
        pci = PciDevice.new_with_id(
          vm_host_id: vmh.id,
          slot: "01:00.0",
          device_class: "0300",
          vendor: "10de",
          device: "20b5",
          numa_node: nil,
          iommu_group: 0,
        )
        vmh.save_changes
        pci.save_changes

        visit "#{project.path}/vm"
        click_link "Create GPU Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create GPU Virtual Machine")
        expect(page).to have_content "GPU"
        expect(page).to have_no_content "Virginia, US"
        expect(page).to have_no_content "Burstable"
        click_button "Create"
        expect(page).to have_flash_error("empty string provided for parameter public_key")

        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"
        choose option: "1:20b5"
        expect(page).to have_content "GPU"
        expect(page).to have_no_content "Virginia, US"
        expect(page).to have_no_content "Burstable"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)

        pci.update(vm_id: Vm.first.id)
        page.refresh
        expect(page).to have_content "1x NVIDIA A100 80GB PCIe"

        visit "#{project.path}/vm"
        click_link "Create Virtual Machine"
        expect(page).to have_no_content "GPU"
      end

      it "cannot create a virtual machine with gpu if choosing create virtual machine page" do
        project
        project.set_ff_gpu_vm(true)
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location::HETZNER_FSN1_ID).subject
        pci = PciDevice.new_with_id(
          vm_host_id: vmh.id,
          slot: "01:00.0",
          device_class: "0300",
          vendor: "10de",
          device: "20b5",
          numa_node: nil,
          iommu_group: 0,
        )
        vmh.save_changes
        pci.save_changes

        visit "#{project.path}/vm"
        click_link "Create Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_no_content "GPU"
        expect(page).to have_content "Virginia, US"
        expect(page).to have_content "Burstable"

        click_button "Create"
        expect(page).to have_flash_error("empty string provided for parameter public_key")

        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        expect(page).to have_no_content "GPU"
        expect(page).to have_content "Virginia, US"
        expect(page).to have_content "Burstable"
      end

      it "shows invisible locations if feature flag is enabled" do
        project
        project.set_ff_gpu_vm(true)
        project.set_ff_visible_locations(["latitude-ai"])
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location[name: "latitude-ai"].id).subject
        pci = PciDevice.new_with_id(
          vm_host_id: vmh.id,
          slot: "01:00.0",
          device_class: "0300",
          vendor: "10de",
          device: "20b5",
          numa_node: nil,
          iommu_group: 0,
        )
        vmh.save_changes
        pci.save_changes

        visit "#{project.path}/vm"
        click_link "Create GPU Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create GPU Virtual Machine")
        expect(page).to have_content "GPU"
        expect(page).to have_content "latitude-ai"
      end

      it "shows locations with gpus on hosts owned by the project, but not those owned by other projects" do
        project
        project.set_ff_gpu_vm(true)
        project.set_ff_visible_locations(["us-west-u1-ps"])
        other_project_id = Project.create(name: "other").id
        [["::1", "us-west-u1-dedicated", project.id], ["::2", "us-west-u1-ps", other_project_id]].each do |ip, location_name, project_id|
          vmh = Prog::Vm::HostNexus.assemble(ip, location_id: Location[name: location_name].id).subject
          vmh.update(project_id:)
          PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0300", vendor: "10de", device: "3182", numa_node: nil, iommu_group: 0)
        end

        visit "#{project.path}/vm"
        click_link "Create GPU Virtual Machine"

        expect(page.title).to eq("Ubicloud - Create GPU Virtual Machine")
        expect(page).to have_content "SF Bay Area, US (Dedicated)"
        expect(page).to have_content "$0.00/mo"
        expect(page).to have_no_content "PS: SF Bay Area, US"
      end

      it "does not offer gpus of hosts without an owner in dedicated locations" do
        project.set_ff_gpu_vm(true)
        project.set_ff_visible_locations(["us-west-u1-dedicated"])
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location[name: "us-west-u1-dedicated"].id).subject
        PciDevice.create(vm_host_id: vmh.id, slot: "01:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: 0)

        visit "#{project.path}/vm/create?show_gpu=true"

        expect(page).to have_flash_error("Unfortunately, no virtual machines with GPUs are currently available.")
      end

      it "offers sizes with gpus with their gpus, with one volume per gpu" do
        project.set_ff_gpu_vm(true)
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location[name: "us-west-u1-dedicated"].id).subject
        vmh.update(project_id: project.id)
        8.times do
          PciDevice.create(vm_host_id: vmh.id, slot: "0#{it}:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: it / 4, iommu_group: it)
        end

        visit "#{project.path}/vm/create?show_gpu=true"

        expect(page.title).to eq("Ubicloud - Create GPU Virtual Machine")
        expect(page).to have_content "96 vCPUs / 864 GB RAM"
        expect(page).to have_content "4 × 1600GB"
        expect(page).to have_content "4 × 3200GB"
        expect(page.find("input[name=size][value=b300-4]").find(:xpath, "..")[:class].split).to include("form_gpu_4:3182")
        expect(page.all("input[name=size][value=standard-2]", visible: :all).flat_map { it.find(:xpath, "..")[:class].split }).not_to include(start_with("form_gpu_"))
      end

      it "offers sizes with gpus only in dedicated locations" do
        project.set_ff_gpu_vm(true)
        project.set_ff_visible_locations(["us-west-u1-ps"])
        dedicated, ps = [["::1", "us-west-u1-dedicated", project.id], ["::2", "us-west-u1-ps", nil]].map do |ip, location_name, project_id|
          vmh = Prog::Vm::HostNexus.assemble(ip, location_id: Location[name: location_name].id).subject
          vmh.update(project_id:)
          4.times { PciDevice.create(vm_host_id: vmh.id, slot: "0#{it}:00.0", device_class: "0302", vendor: "10de", device: "3182", numa_node: 0, iommu_group: it) }
          vmh.location
        end

        visit "#{project.path}/vm/create?show_gpu=true"

        size_classes = ->(size) { page.all("input[name=size][value=#{size}]", visible: :all).map { it.find(:xpath, "..", visible: :all)[:class].split } }
        expect(size_classes["b300-4"]).to all(include("form_location_#{dedicated.ubid}"))
        expect(size_classes["standard-30"]).to include(include("form_location_#{ps.ubid}", "form_gpu_4:3182"))
      end

      it "offers sizes for dedicated locations without gpus only in dedicated locations" do
        dedicated = Location[name: "eu-west-u1-dedicated"]
        Prog::Vm::HostNexus.assemble("::1", location_id: dedicated.id).subject.update(project_id: project.id)

        visit "#{project.path}/vm/create"

        size_classes = ->(size) { page.all("input[name=size][value=#{size}]", visible: :all).map { it.find(:xpath, "..", visible: :all)[:class].split } }
        expect(size_classes["standard-120"]).not_to be_empty
        expect(size_classes["standard-120"]).to all(include("form_location_#{dedicated.ubid}"))
        expect(size_classes["standard-60"]).to include(include("form_location_#{Location[Location::HETZNER_FSN1_ID].ubid}"))
        expect(page).to have_content "120 vCPUs / 480 GB RAM"
      end

      it "cannot create a virtual machine with gpu if feature switch is disabled" do
        project
        vmh = Prog::Vm::HostNexus.assemble("::1", location_id: Location::HETZNER_FSN1_ID).subject
        pci = PciDevice.new_with_id(
          vm_host_id: vmh.id,
          slot: "01:00.0",
          device_class: "0300",
          vendor: "10de",
          device: "20b5",
          numa_node: nil,
          iommu_group: 0,
        )
        vmh.save_changes
        pci.save_changes

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        expect(page).to have_no_content "GPU"
      end

      it "can create new virtual machine with chosen private subnet" do
        project
        ps_id = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1").id
        ps = PrivateSubnet[ps_id]
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content ps.name
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        select match: :prefer_exact, text: ps.name
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.id).to eq(ps.id)
      end

      it "can create new virtual machine in default location subnet" do
        project
        ps_id = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1").id
        ps = PrivateSubnet[ps_id]
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content "Default"
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        select match: :prefer_exact, text: "Default"
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(Vm.count).to eq(1)
        expect(Vm.first.project_id).to eq(project.id)
        expect(Vm.first.private_subnets.first.id).not_to eq(ps.id)
        expect(Vm.first.private_subnets.first.name).to eq("default-#{ps.location.display_name}")

        # can create a second vm in the same location and it will use the same subnet
        visit "#{project.path}/vm/create"
        fill_in "Name", with: "dummy-vm-2"
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        select match: :prefer_exact, text: "Default"
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - dummy-vm-2")
        expect(Vm.count).to eq(2)
        expect(Vm.find(name: "dummy-vm-2").private_subnets.first.id).to eq(Vm.find(name: "dummy-vm").private_subnets.first.id)
      end

      it "can not create virtual machine with invalid name" do
        project
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")

        fill_in "Name", with: "invalid name"
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content "Name must only contain"
        expect((find_field name: "name")["value"]).to eq("invalid name")
      end

      it "can not create virtual machine with same name" do
        project
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")

        fill_in "Name", with: vm.name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_flash_error("project_id and location_id and name is already taken")
      end

      it "cannot create virtual machine if project has hit spending cutoff" do
        cutoff_project(project)
        visit "#{project.path}/vm/create"

        fill_in "Name", with: "dummy-vm"
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect_cutoff_redirect(project)
        expect(Vm.count).to eq 0
      end

      it "can not create virtual machine if project has no valid payment method" do
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project).twice
        expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)

        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content "Project doesn't have valid billing information"

        fill_in "Name", with: "dummy-vm"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")
        expect(page).to have_content "Project doesn't have valid billing information"
      end

      it "can not select invisible location" do
        project
        visit "#{project.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Create Virtual Machine")

        expect { choose option: "6b9ef786-b842-8420-8c65-c25e3d4bdf3d" }.to raise_error Capybara::ElementNotFound
      end

      it "cannot create vm in invisible location" do
        project
        visit "#{project.path}/vm/create"
        fill_in "Name", with: "dummy-vm"
        choose option: Location::HETZNER_FSN1_UBID

        Location.where(id: Location::HETZNER_FSN1_ID).update(visible: false)
        click_button "Create"
        expect(page.status_code).to eq(404)
      end

      it "cannot create vm in private location tied to other project" do
        project
        visit "#{project.path}/vm/create"
        fill_in "Name", with: "dummy-vm"
        choose option: Location::HETZNER_FSN1_UBID

        Location.where(id: Location::HETZNER_FSN1_ID).update(visible: false, project_id: project_wo_permissions.id)
        click_button "Create"
        expect(page.status_code).to eq(404)
      end

      it "can create vm in private location tied to current project" do
        project
        visit "#{project.path}/vm/create"
        name = "dummy-vm"
        fill_in "Name", with: name
        fill_in "SSH Public Key", with: "a a"
        choose option: Location::HETZNER_FSN1_UBID

        Location.where(id: Location::HETZNER_FSN1_ID).update(visible: false, project_id: project.id)
        click_button "Create"
        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
      end

      it "can not create vm in a project when does not have permissions" do
        project_wo_permissions
        visit "#{project_wo_permissions.path}/vm/create"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "cannot create vm when location not exist" do
        visit "#{project.path}/vm/create"
        expect(page.title).to eq("Ubicloud - Create Virtual Machine")

        fill_in "Name", with: "cannotcreate"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "ubuntu-jammy"
        choose option: "standard-2"

        Location[Location::HETZNER_FSN1_ID].destroy
        click_button "Create"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content("ResourceNotFound")
      end
    end

    describe "show" do
      it "can show virtual machine details" do
        vm
        visit "#{project.path}/vm"

        expect(page.title).to eq("Ubicloud - Virtual Machines")
        expect(page).to have_content vm.name

        click_link vm.name, href: "#{project.path}#{vm.path}"

        expect(page.title).to eq("Ubicloud - #{vm.name}")
        expect(page).to have_content vm.name
        expect(page).to have_content "Ubuntu Noble 24.04 LTS"
      end

      it "shows the raw boot image reference when the boot image is a machine image" do
        vm.update(boot_image: "my-image@latest")
        visit "#{project.path}#{vm.path}"
        expect(page).to have_content "my-image@latest"
      end

      it "does not show storage size when virtual machine has no storage volumes" do
        expect(vm.storage_size_gib).to be > 0
        visit "#{project.path}#{vm.path}"
        expect(page).to have_content "#{vm.storage_size_gib} GB"

        vm.vm_storage_volumes_dataset.destroy
        visit "#{project.path}#{vm.path}"
        expect(page).to have_content vm.name
        expect(page).to have_no_content(/\d+ GB/)
      end

      it "raises forbidden when does not have permissions" do
        visit "#{project_wo_permissions.path}#{vm_wo_permission.path}"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "raises not found when virtual machine not exists" do
        visit "#{project.path}/location/eu-central-h1/vm/08s56d4kaj94xsmrnf5v5m3mav"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end

      it "cannot list when location not exist" do
        visit "#{project.path}/location/not-exist-location/vm"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "networking" do
      it "shows firewall rules" do
        visit "#{project.path}#{vm.path}"
        within("#vm-submenu") { click_link "Networking" }
        expect(page.all("#vm-firewall-rules td").map(&:text)).to eq [
          "default-eu-central-h1-default", "0.0.0.0/0", "TCP 0..65535",
          "default-eu-central-h1-default", "0.0.0.0/0", "UDP 0..65535",
          "default-eu-central-h1-default", "::/0", "TCP 0..65535",
          "default-eu-central-h1-default", "::/0", "UDP 0..65535",
        ]
        page.all("#vm-firewall-rules td a").first.click
        expect(page.title).to eq "Ubicloud - default-eu-central-h1-default"
      end

      it "does not link to firewalls that are not viewable" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Vm:view"])
        visit "#{project_wo_permissions.path}#{vm_wo_permission.path}/networking"
        expect(page.all("#vm-firewall-rules td").map(&:text)).to eq [
          "default-eu-central-h1-default", "0.0.0.0/0", "TCP 0..65535",
          "default-eu-central-h1-default", "0.0.0.0/0", "UDP 0..65535",
          "default-eu-central-h1-default", "::/0", "TCP 0..65535",
          "default-eu-central-h1-default", "::/0", "UDP 0..65535",
        ]
        expect(page.all("#vm-firewall-rules td a").to_a).to eq []
      end
    end

    describe "serial-log" do
      before { vm.update(vm_host_id: create_vm_host.id) }

      it "starts a fetch automatically the first time the page is visited" do
        visit "#{project.path}#{vm.path}"
        within("#vm-submenu") { click_link "Serial Log" }
        expect(page).to have_content "Fetching serial console log"
        expect(page).to have_button("Fetch latest", disabled: true)
      end

      it "shows the output once a fetch has succeeded" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "boot ok", run_at: Time.now)
        visit "#{project.path}#{vm.path}/serial-log"
        expect(page).to have_content "boot ok"
      end

      it "disables the fetch button with a countdown while in the fetch cooldown" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "boot ok", run_at: Time.now)
        visit "#{project.path}#{vm.path}/serial-log"

        button = find_button("Fetch latest", disabled: true)
        expect(button["data-countdown-until"].to_i).to be_within(5).of(Time.now.to_i + 60)
      end

      it "does not disable the fetch button once the cooldown has passed" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "boot ok", run_at: Time.now - 61)
        visit "#{project.path}#{vm.path}/serial-log"
        expect(page).to have_button("Fetch latest", disabled: false)
      end

      it "starts a new fetch when the fetch latest button is clicked after the cooldown" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "boot ok", run_at: Time.now - 61)
        visit "#{project.path}#{vm.path}/serial-log"

        click_button "Fetch latest"

        expect(page).to have_content "Fetching serial console log"
        expect(RunCommand.where(vm_id: vm.id, command: "fetch_serial_log").first.status).to eq "created"
      end

      it "shows the error message when the last fetch failed, without exposing internal details" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "failed", output: nil, run_at: Time.now)
        visit "#{project.path}#{vm.path}/serial-log"
        expect(page).to have_content "Failed to fetch serial console log."
      end
    end

    describe "rename" do
      it "can rename virtual machine" do
        old_name = vm.name
        visit "#{project.path}#{vm.path}/settings"
        fill_in "name", with: "new-name%"
        click_button "Rename"
        expect(page).to have_flash_error("Validation failed for following fields: name")
        expect(page).to have_content("Name must only contain lowercase letters, numbers, and hyphens and have max length 63.")
        expect(vm.reload.name).to eq old_name

        fill_in "name", with: "new-name"
        click_button "Rename"
        expect(page).to have_flash_notice("Name updated")
        expect(vm.reload.name).to eq "new-name"
        expect(page).to have_content("new-name")
      end

      it "does not show rename option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])
        visit "#{project_wo_permissions.path}#{vm_wo_permission.path}/settings"
        expect(page).to have_no_content("Rename")
      end
    end

    describe "set-maintenance-window" do
      it "sets maintenance window to nil when empty string is passed" do
        vm.update(maintenance_window_start_at: 9)
        visit "#{project.path}#{vm.path}/settings"

        select "No Maintenance Window", from: "maintenance_window_start_at"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is unset"
        expect(vm.reload.maintenance_window_start_at).to be_nil
      end

      it "sets maintenance window to 0 when 0 is passed" do
        vm.update(maintenance_window_start_at: 9)
        visit "#{project.path}#{vm.path}/settings"

        select "00:00 - 02:00 (UTC)", from: "maintenance_window_start_at"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is set"
        expect(vm.reload.maintenance_window_start_at).to eq(0)
      end
    end

    describe "delete" do
      it "can delete virtual machine" do
        visit "#{project.path}#{vm.path}"
        within("#vm-submenu") { click_link "Settings" }

        within("#vm-delete-#{vm.ubid}") do
          click_button "Delete"
        end
        expect(page).to have_flash_notice("Virtual machine scheduled for deletion.")

        expect(SemSnap.new(vm.id).set?("destroy")).to be true
      end

      it "can not delete virtual machine when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Vm:view"])

        visit "#{project_wo_permissions.path}#{vm_wo_permission.path}/settings"
        expect(page.title).to eq "Ubicloud - dummy-vm-2"

        expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
      end

      it "can not delete a VM that is being captured as a machine image version" do
        metal = create_machine_image_version_metal
        metal.update(pinned_source_vm_id: vm.id)

        visit "#{project.path}#{vm.path}/settings"
        within("#vm-delete-#{vm.ubid}") { click_button "Delete" }

        expect(page).to have_flash_error("Cannot delete VM while it is being captured as a machine image version")
        expect(SemSnap.new(vm.id).set?("destroy")).to be false
      end
    end

    %w[restart start stop].freeze.each do |action|
      describe action do
        it "can #{action} vm" do
          if action == "start"
            vm.strand.update(label: "stopped")
          else
            vm.update(display_state: "running")
          end

          visit "#{project.path}#{vm.path}"
          within("#vm-submenu") { click_link "Settings" }
          click_button action.capitalize

          expect(page.status_code).to eq(200)
          expect(vm.send(:"#{action}_set?")).to be true
          if action == "stop"
            expect(page).to have_flash_notice("Scheduled stop of #{vm.name}. Note that stopped VMs still accrue billing charges. To stop billing charges, delete the VM.")
          else
            expect(page).to have_flash_notice("Scheduled #{action} of #{vm.name}")
          end
        end

        it "cannot #{action} AWS VM" do
          vm.update(location: Location[name: "us-east-1"])
          if action == "start"
            vm.strand.update(label: "stopped")
          else
            vm.update(display_state: "running")
          end

          visit "#{project.path}#{vm.path}"
          within("#vm-submenu") { click_link "Settings" }
          expect(page).to have_no_content action.capitalize
        end

        it "cannot #{action} vm not in state supporting it" do
          visit "#{project.path}#{vm.path}"
          within("#vm-submenu") { click_link "Settings" }
          expect(page).to have_no_content action.capitalize
        end

        it "can not #{action} virtual machine without edit permissions" do
          AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Vm:view"])

          visit "#{project_wo_permissions.path}#{vm_wo_permission.path}/settings"
          expect(page.title).to eq "Ubicloud - dummy-vm-2"

          expect(page).to have_no_content action.capitalize
        end
      end
    end

    describe "start" do
      it "can not start a VM that is being captured as a machine image version" do
        vm.strand.update(label: "stopped")
        metal = create_machine_image_version_metal(project_id: project.id, location_id: vm.location_id, name: "my-image", version: "v1")
        metal.update(pinned_source_vm_id: vm.id)

        visit "#{project.path}#{vm.path}"
        within("#vm-submenu") { click_link "Settings" }
        click_button "Start"
        expect(page).to have_flash_error("Cannot start VM while it is being captured as a machine image version")
        expect(vm.start_set?).to be false
      end
    end
  end
end

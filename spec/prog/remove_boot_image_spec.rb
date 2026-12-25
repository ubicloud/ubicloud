# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::RemoveBootImage do
  subject(:rbi) {
    strand = Strand.create_with_id(boot_image, prog: "RemoveBootImage", label: "start")
    described_class.new(strand)
  }

  let(:sshable) { rbi.boot_image.vm_host.sshable }
  let(:vm_host) { create_vm_host }
  let(:boot_image) { BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14) }

  describe "#start" do
    it "deactivates and hops to wait_volumes" do
      expect { rbi.start }.to hop("wait_volumes")
      expect(boot_image.reload.activated_at).to be_nil
    end
  end

  describe "#wait_volumes" do
    it "hops to remove if all volumes are removed" do
      expect { rbi.wait_volumes }.to hop("remove")
    end

    it "waits for volumes to be removed" do
      vm = create_vm(vm_host_id: vm_host.id)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 20, disk_index: 0, boot_image_id: boot_image.id)
      expect { rbi.wait_volumes }.to nap(30)
    end

    it "waits for the host's copies of ember templates made from it to be deleted" do
      template = create_ember_template(data_image: "#{boot_image.name}-#{boot_image.version}")
      other_host = create_vm_host
      EmberTemplateHost.create(ember_template_id: template.id, vm_host_id: other_host.id)
      expect { rbi.wait_volumes }.to hop("remove")
      EmberTemplateHost.create(ember_template_id: template.id, vm_host_id: vm_host.id)
      expect { rbi.wait_volumes }.to nap(30)
    end
  end

  describe "#remove" do
    it "removes image and pops" do
      expect(sshable).to receive(:_cmd).with("sudo rm -f /var/storage/images/ubuntu-jammy-20220202.raw")
      expect { rbi.remove }.to hop("update_database")
    end
  end

  describe "#update_database" do
    it "updates storage and destroys boot image" do
      storage_device = StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", available_storage_gib: 100, total_storage_gib: 200)
      expect { rbi.update_database }.to exit({"msg" => "Boot image was removed."})
      expect(BootImage[boot_image.id]).to be_nil
      expect(storage_device.reload.available_storage_gib).to eq(114)
    end
  end
end

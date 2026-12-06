# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Test::HetznerServer do
  subject(:hs_test) { described_class.new(described_class.assemble) }

  let(:hetzner_api) { instance_double(Hosting::HetznerApis) }
  let(:vm_host) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }
  let(:strand) { hs_test.strand }

  before {
    allow(Config).to receive(:e2e_hetzner_server_id).and_return("1.1.1.1")
    refresh_frame(hs_test, new_frame: {
      "vm_host_id" => vm_host.id,
      "hetzner_ssh_keypair" => "oOtAbOGFVHJjFyeQBgSfghi+YBuyQzBRsKABGZhOmDpmwxqx681mscsGBLaQ\n2iWQsOYBBVLDtQWe/gf3NRNyBw==\n",
      "server_id" => "1234",
      "additional_boot_images" => [],
      "setup_host?" => true,
    })
    allow(hs_test).to receive(:hetzner_api).and_return(hetzner_api)
  }

  describe "#assemble" do
    it "fails if E2E_HETZNER_SERVER_ID not provided" do
      expect(Config).to receive(:e2e_hetzner_server_id).and_return("")
      expect { described_class.assemble }.to raise_error RuntimeError, "E2E_HETZNER_SERVER_ID must be a nonempty string"
    end

    it "uses exiting vm host if given" do
      HostProvider.create do |hp|
        hp.server_identifier = "1234"
        hp.provider_name = HostProvider::HETZNER_PROVIDER_NAME
        hp.id = vm_host.id
      end
      st = described_class.assemble(vm_host_id: vm_host.id)
      expect(st.stack.first["vm_host_id"]).to eq(vm_host.id)
      expect(st.stack.first["hostname"]).to eq("1.1.1.1")
      expect(st.stack.first["setup_host?"]).to be(false)
    end
  end

  describe "#start" do
    it "hops to fetch_hostname if setup_host is true" do
      refresh_frame(hs_test, new_values: {"setup_host?" => true})
      expect { hs_test.start }.to hop("fetch_hostname")
    end

    it "hops to wait_setup_host if vm_host_id is given" do
      refresh_frame(hs_test, new_values: {"vm_host_id" => "123", "setup_host?" => false})
      expect { hs_test.start }.to hop("wait_setup_host")
    end
  end

  describe "#fetch_hostname" do
    it "can fetch hostname" do
      expect(hetzner_api).to receive(:get_main_ip4)
      expect { hs_test.fetch_hostname }.to hop("enable_rescue")
    end
  end

  describe "#enable_rescue" do
    it "enables rescue mode and triggers a hardware reset" do
      expect(hetzner_api).to receive(:enable_rescue)
      expect(hetzner_api).to receive(:hardware_reset)
      expect { hs_test.enable_rescue }.to hop("wait_rescue")
    end
  end

  describe "#wait_rescue" do
    it "hops to setup_host once the server is in rescue mode" do
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).and_yield(session)
      expect(session).to receive(:_exec!).with('[ "$(hostname)" = "rescue" ]').and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 0))
      expect { hs_test.wait_rescue }.to hop("setup_host")
    end

    it "naps if the server is not reachable yet" do
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).and_yield(session)
      expect(session).to receive(:_exec!).and_raise(RuntimeError, "ssh failed")
      expect { hs_test.wait_rescue }.to nap(5)
    end

    it "naps if the server is up but not in rescue mode yet" do
      session = Net::SSH::Connection::Session.allocate
      expect(Net::SSH).to receive(:start).and_yield(session)
      expect(session).to receive(:_exec!).with('[ "$(hostname)" = "rescue" ]').and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("", 1))
      expect { hs_test.wait_rescue }.to nap(5)
    end
  end

  describe "#setup_host" do
    before do
      expect(Prog::Vm::HostNexus).to receive(:assemble) do |_hostname, **kwargs|
        expect(kwargs[:install_os]).to be(true)
        expect(kwargs[:provider_name]).to eq(HostProvider::HETZNER_PROVIDER_NAME)
        vm_host.strand
      end
    end

    it "assembles the vm host with install_os and hops to wait_setup_host" do
      expect { hs_test.setup_host }.to hop("wait_setup_host")
    end

    # stub_const does not work on frozen classes.
    if Config.unfrozen_test?
      it "sets the last custom kernel for Ubuntu 24.04" do
        stub_const("Prog::Vm::HostNexus::CUSTOM_KERNELS", {
          ["ubuntu-24.04", "x64", "6.8.0-1.1+ubi1"] => "abc",
          ["ubuntu-24.04", "x64", "6.8.0-2.2+ubi1"] => "def",
          ["ubuntu-26.04", "x64", "7.0.0-1.1+ubi1"] => "ghi",
        })
        frame = vm_host.strand.stack.last
        expect { hs_test.setup_host }.to hop("wait_setup_host")
        expect(vm_host.strand.reload.stack).to eq([frame.merge("custom_kernel_version" => "6.8.0-2.2+ubi1")])
      end

      it "does not set a custom kernel when there is none for Ubuntu 24.04" do
        stub_const("Prog::Vm::HostNexus::CUSTOM_KERNELS", {})
        stack = vm_host.strand.stack
        expect { hs_test.setup_host }.to hop("wait_setup_host")
        expect(vm_host.strand.reload.stack).to eq(stack)
      end
    end
  end

  describe "#wait_setup_host" do
    it "naps if the vm host is not ready yet" do
      vm_host.strand.update(label: "wait_prep")
      expect { hs_test.wait_setup_host }.to nap(15)
    end

    it "puts the image sizes if the vm host is downloading images" do
      vm_host.strand.update(label: "wait_download_boot_images")
      expect(hs_test.vm_host.sshable).to receive(:_cmd).and_return("image_1\nimage_2\n")
      expect(Clog).to receive(:emit).with("image_1\timage_2")
      expect { hs_test.wait_setup_host }.to nap(15)
    end

    it "hops to verify_encrypted_swap if the host is ready" do
      vm_host.strand.update(label: "wait")
      expect { hs_test.wait_setup_host }.to hop("verify_encrypted_swap")
    end
  end

  describe "#verify_encrypted_swap" do
    it "hops to wait if swap is on dm-crypt" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo swapon --show=NAME --noheadings").and_return("/dev/dm-0\n")
      expect { hs_test.verify_encrypted_swap }.to hop("verify_custom_kernel")
    end

    it "fails if swap is not on dm-crypt" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo swapon --show=NAME --noheadings").and_return("/dev/nvme0n1p2\n")
      expect(hs_test.strand).to receive(:update).with(hash_including(exitval: {msg: "swap is not on a dm-crypt device: /dev/nvme0n1p2"}))
      expect { hs_test.verify_encrypted_swap }.to hop("failed")
    end
  end

  describe "#verify_custom_kernel" do
    before do
      Prog::Vm::HostNexus.set_custom_kernel_version(vm_host.id, "6.8.0-1.1+ubi1")
    end

    it "hops to wait if the host runs the custom kernel" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("cat /proc/version_signature").and_return("Ubuntu 6.8.0-1.1+ubi1-generic 6.8.12\n")
      expect { hs_test.verify_custom_kernel }.to hop("wait")
    end

    it "fails if the host does not run the custom kernel" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("cat /proc/version_signature").and_return("Ubuntu 6.8.0-1.1-generic 6.8.12\n")
      expect(hs_test.strand).to receive(:update).with(hash_including(exitval: {msg: "host does not run the custom kernel 6.8.0-1.1+ubi1: Ubuntu 6.8.0-1.1-generic 6.8.12"}))
      expect { hs_test.verify_custom_kernel }.to hop("failed")
    end

    it "hops to wait if the host has no custom kernel version" do
      vm_host.strand.update(stack: [{}])
      expect { hs_test.verify_custom_kernel }.to hop("wait")
    end

    it "hops to wait if the test did not set up the host" do
      refresh_frame(hs_test, new_values: {"setup_host?" => false})
      expect { hs_test.verify_custom_kernel }.to hop("wait")
    end
  end

  describe "#wait" do
    it "hops to verify_cleanup when needed" do
      hs_test.incr_verify_cleanup_and_destroy
      expect { hs_test.wait }.to hop("verify_cleanup")
    end

    it "naps" do
      expect { hs_test.wait }.to nap(15)
    end
  end

  describe "#verify_cleanup" do
    it "hops to verify_vm_dir_purged" do
      expect { hs_test.verify_cleanup }.to hop("verify_vm_dir_purged")
    end

    it "naps if vm_host has vms" do
      create_vm(vm_host_id: vm_host.id)
      expect { hs_test.verify_cleanup }.to nap(15)
    end
  end

  describe "#verify_vm_dir_purged" do
    it "doesn't fail if /vm is empty" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /vm").and_return("")
      expect { hs_test.verify_vm_dir_purged }.to hop("verify_storage_files_purged")
    end

    it "fails if /vm is not empty" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /vm").and_return("vm1\nvm2\n")
      expect { hs_test.verify_vm_dir_purged }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "VM directory not empty: [\"vm1\", \"vm2\"]"})
    end
  end

  describe "#verify_storage_files_purged" do
    it "succeeds if /var/storage and /var/storage/vhost are empty" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /var/storage").and_return("vhost\nimages\ndevices\n")
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /var/storage/vhost").and_return("")
      expect { hs_test.verify_storage_files_purged }.to hop("verify_slices_purged")
    end

    it "fails if /var/storage has disks" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /var/storage").and_return("vhost\nimages\ndevices\ndisk1\ndisk2\n")
      expect { hs_test.verify_storage_files_purged }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "VM disks not empty: [\"disk1\", \"disk2\"]"})
    end

    it "fails if /var/storage/vhost has files" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /var/storage").and_return("vhost\nimages\ndevices\n")
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /var/storage/vhost").and_return("file1\nfile2\n")
      expect { hs_test.verify_storage_files_purged }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "vhost directory not empty: [\"file1\", \"file2\"]"})
    end
  end

  describe "#verify_slices_purged" do
    it "hops to verify_resources_reclaimed when no VM slice units remain, ignoring unrelated slices" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /etc/systemd/system").and_return("multi-user.target.wants\nsshd.service\nsystem-modprobe.slice\n")
      expect { hs_test.verify_slices_purged }.to hop("verify_resources_reclaimed")
    end

    it "fails if any slice unit files remain" do
      expect(hs_test.vm_host.sshable).to receive(:_cmd).with("sudo ls -1 /etc/systemd/system").and_return("sshd.service\nstandard_vm123456.slice\nburstable_vm654321.slice\n")
      expect { hs_test.verify_slices_purged }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "VM host slices not purged: [\"standard_vm123456.slice\", \"burstable_vm654321.slice\"]"})
    end
  end

  describe "#verify_resources_reclaimed" do
    before {
      vm_host.update(total_cpus: 16, total_cores: 8)
      vm_host.add_storage_device(name: "DEFAULT", total_storage_gib: 6800, available_storage_gib: 860)
    }

    it "fails if used_cores not reclaimed" do
      vm_host.update(used_cores: 5)
      expect { hs_test.verify_resources_reclaimed }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "used_cores is expected to be 0, actual: 5"})
    end

    it "allows the SPDK-reserved cores to remain in used_cores" do
      2.times { |i| VmHostCpu.create(vm_host_id: vm_host.id, cpu_number: i, io: true) }
      vm_host.update(used_cores: 1)
      refresh_frame(hs_test, new_values: {"available_storage_gib" => 860})
      expect { hs_test.verify_resources_reclaimed }.to hop("destroy_vm_host")
    end

    it "allows the VPP-reserved cores to remain in used_cores" do
      2.times { |i| VmHostCpu.create(vm_host_id: vm_host.id, cpu_number: i, io: true) }
      2.times { |i| VmHostCpu.create(vm_host_id: vm_host.id, cpu_number: i + 2, io: false, vpp: true) }
      vm_host.update(used_cores: 2)
      refresh_frame(hs_test, new_values: {"available_storage_gib" => 860})
      expect { hs_test.verify_resources_reclaimed }.to hop("destroy_vm_host")
    end

    it "fails if used_hugepages_1g not reclaimed" do
      vm_host.update(used_cores: 0, total_hugepages_1g: 384, used_hugepages_1g: 70)
      expect { hs_test.verify_resources_reclaimed }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "used_hugepages_1g is expected to be zero, actual: 70"})
    end

    it "fails if available_storage_gib not reclaimed" do
      refresh_frame(hs_test, new_values: {"available_storage_gib" => 500})
      expect { hs_test.verify_resources_reclaimed }.to hop("failed")
      expect(strand.reload.exitval).to eq({"msg" => "available_storage_gib was not reclaimed as expected: 500, actual: 860"})
    end

    it "hops to destroy_vm_host after resource verified" do
      refresh_frame(hs_test, new_values: {"available_storage_gib" => 860})
      expect { hs_test.verify_resources_reclaimed }.to hop("destroy_vm_host")
    end

    it "counts boot images downloaded after the baseline as reclaimed storage" do
      vm_host.storage_devices.first.update(available_storage_gib: 710)
      BootImage.create(vm_host_id: vm_host.id, name: "github-ubuntu-2404", version: "1", activated_at: Time.now, size_gib: 150)
      refresh_frame(hs_test, new_values: {"available_storage_gib" => 860})
      expect { hs_test.verify_resources_reclaimed }.to hop("destroy_vm_host")
    end
  end

  describe "#destroy" do
    it "does not delete key and vm host if existing vm host used" do
      refresh_frame(hs_test, new_values: {"setup_host?" => false})
      expect { hs_test.destroy_vm_host }.to hop("finish")
    end

    it "deletes vm host" do
      refresh_frame(hs_test, new_values: {"setup_host?" => true})
      expect { hs_test.destroy_vm_host }.to hop("wait_vm_host_destroyed")
      expect(vm_host.destroy_set?).to be true
    end
  end

  describe "#wait_vm_host_destroyed" do
    it "naps if the vm host isn't deleted yet" do
      expect { hs_test.wait_vm_host_destroyed }.to nap(10)
    end

    it "hops to finish if the vm host destroyed" do
      vm_host.destroy
      expect { hs_test.wait_vm_host_destroyed }.to hop("finish")
    end
  end

  describe "#finish" do
    it "exits" do
      expect { hs_test.finish }.to exit({"msg" => "HetznerServer tests finished!"})
    end
  end

  describe "#failed" do
    it "naps" do
      expect { hs_test.failed }.to nap(15)
    end
  end

  describe "#hetzner_api" do
    it "can create a HetznerApis instance" do
      allow(hs_test).to receive(:hetzner_api).and_call_original
      expect(hs_test.hetzner_api).not_to be_nil
    end
  end

  describe "#vm_host" do
    it "returns the vm_host" do
      vmh = create_vm_host
      prg = described_class.new(Strand.new(stack: [{"vm_host_id" => vmh.id}]))
      expect(prg.vm_host).to eq(vmh)
    end
  end
end

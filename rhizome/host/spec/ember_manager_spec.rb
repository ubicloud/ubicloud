# frozen_string_literal: true

require_relative "../lib/ember_manager"
require "tmpdir"

RSpec.describe EmberManager do
  subject(:manager) {
    described_class.new(max_slots: 3, ip6_block: "2a01:4f8:120:9208:2::/79", ch_version: "53.0")
  }

  def expect_userfaultfd(gid:, mode:)
    expect(File).to receive(:stat).with("/dev/userfaultfd").and_return(instance_double(File::Stat, gid: gid, mode: mode))
    allow(Etc).to receive(:getgrnam).with("ember").and_return(Etc::Group.new("ember", "x", 990))
  end

  def expect_host_prepared
    expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(true)
    expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/ch-remote").and_return(true)
    expect(File).to receive(:exist?).with("/dev/userfaultfd").and_return(true)
    expect(FileUtils).to receive(:mkdir_p).with([EmberConfig::VM_ROOT, EmberConfig::STATE_DIR, EmberConfig::TEMPLATE_ROOT])
    expect(manager).to receive(:_run_command).with("groupadd", "--force", "--system", "ember")
    expect(manager).to receive(:safe_write_to_file).with("/etc/udev/rules.d/90-ember-userfaultfd.rules", %(KERNEL=="userfaultfd", GROUP="ember", MODE="0660"\n))
    expect(manager).to receive(:_run_command).with("udevadm", "control", "--reload")
    expect(manager).to receive(:_run_command).with("udevadm", "trigger", "--name-match=userfaultfd")
    expect(manager).to receive(:_run_command).with("udevadm", "settle")
    expect(manager).to receive(:_run_command).with("sysctl", "-q", "-w", "vm.unprivileged_userfaultfd=0")
    expect_userfaultfd(gid: 990, mode: 0o20660)
    expect(manager).to receive(:safe_write_to_file).with("/etc/systemd/system/ember.slice", /MemoryAccounting=true/)
    expect(manager).to receive(:_run_command).with("systemctl", "daemon-reload")
  end

  describe "#setup" do
    it "prepares the host and creates the slots that are not ready" do
      expect_host_prepared
      ready = [true, false, false]
      3.times do |index|
        slot = instance_double(Slot, ready?: ready[index])
        expect(Slot).to receive(:new).with(index, ip6_block: "2a01:4f8:120:9208:2::/79").and_return(slot)
        if ready[index]
          expect(slot).not_to receive(:create)
        else
          expect(slot).to receive(:create)
        end
      end
      expect(manager.setup).to eq({"slots" => 3, "created" => 2})
    end

    it "refuses a host without the cloud-hypervisor version embers run on" do
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(false)
      expect(FileUtils).not_to receive(:mkdir_p)
      expect { manager.setup }.to raise_error(RuntimeError, "cloud-hypervisor 53.0 is not installed")
    end

    it "refuses a kernel without /dev/userfaultfd" do
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/cloud-hypervisor").and_return(true)
      expect(File).to receive(:exist?).with("/opt/cloud-hypervisor/v53.0/ch-remote").and_return(true)
      expect(File).to receive(:exist?).with("/dev/userfaultfd").and_return(false)
      expect(FileUtils).not_to receive(:mkdir_p)
      expect { manager.setup }.to raise_error(RuntimeError, "/dev/userfaultfd is missing; embers need kernel 6.1 or later")
    end
  end

  describe "#restrict_userfaultfd" do
    before do
      allow(manager).to receive(:_run_command)
      allow(manager).to receive(:safe_write_to_file)
    end

    it "fails when the device did not end up with the ember group" do
      expect_userfaultfd(gid: 0, mode: 0o20660)
      expect { manager.restrict_userfaultfd }.to raise_error(RuntimeError, "/dev/userfaultfd is not group ember with mode 0660")
    end

    it "fails when the device is open to others" do
      expect_userfaultfd(gid: 990, mode: 0o20666)
      expect { manager.restrict_userfaultfd }.to raise_error(RuntimeError, "/dev/userfaultfd is not group ember with mode 0660")
    end
  end

  describe "templates" do
    let(:vm) { instance_double(EmberVm) }

    around do |example|
      Dir.mktmpdir do |dir|
        @root = dir
        example.run
      end
    end

    before do
      stub_const("EmberConfig::STATE_DIR", File.join(@root, "state"))
      stub_const("EmberConfig::TEMPLATE_ROOT", File.join(@root, "templates"))
      stub_const("EmberConfig::IMAGE_ROOT", File.join(@root, "images"))
      FileUtils.mkdir_p(EmberConfig::IMAGE_ROOT)
      %w[root pgdata].each { |image| File.write(File.join(EmberConfig::IMAGE_ROOT, "#{image}.raw"), "") }
      allow(EmberVm).to receive(:new).and_return(vm)
    end

    describe ".for_template_build" do
      it "is a manager for the host that asked for the build" do
        FileUtils.mkdir_p(EmberConfig::STATE_DIR)
        host = {max_slots: 3, ip6_block: "2a01:4f8:120:9208:2::/79", ch_version: "53.0"}
        File.write(described_class.template_payload_file("ct1"), JSON.generate({host: host}))
        expect(described_class).to receive(:new).with(max_slots: 3, ip6_block: "2a01:4f8:120:9208:2::/79",
          ch_version: "53.0").and_return(manager)
        expect(described_class.for_template_build("ct1")).to eq(manager)
      end
    end

    def build_unit(active:)
      call = expect(manager).to receive(:_run_command).with("systemctl", "is-active", "--quiet", "ember-template-ct1.service")
      call.and_raise(CommandFail.new("inactive", "", "")) unless active
    end

    it "is absent before anything has been built" do
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "absent"})
    end

    it "is building while the build's unit runs" do
      manager.send(:write_template_state, "ct1", {"state" => "building"})
      build_unit(active: true)
      expect(manager.template_status("ct1")).to eq({"state" => "building"})
    end

    it "calls a build failed once its unit stopped without recording how it went" do
      manager.send(:write_template_state, "ct1", {"state" => "building"})
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "failed", "detail" => "the build stopped without finishing"})
    end

    it "starts the build as a unit of its own, so the command returns at once" do
      build_unit(active: false)
      expect(manager).to receive(:_run_command) { |*cmd|
        expect(cmd.first(5)).to eq(["systemd-run", "--unit", "ember-template-ct1", "--collect", "--quiet"])
        expect(cmd.last(3)).to eq([File.expand_path("../bin/ember", __dir__), "run-template-build", "ct1"])
      }
      expect(manager.build_template("ct1", root_image: "root", data_image: "pgdata", memory_mib: 384, vcpus: 1, ch_version: "53.0")).to eq({"state" => "building"})
      expect(manager.send(:read_template_state, "ct1")).to eq({"state" => "building"})
      expect(JSON.parse(File.read(described_class.template_payload_file("ct1"))))
        .to eq({"root_image" => "root", "memory_mib" => 384, "vcpus" => 1, "ch_version" => "53.0",
          "host" => {"max_slots" => 3, "ip6_block" => "2a01:4f8:120:9208:2::/79", "ch_version" => "53.0"}})
    end

    it "does not start a build that is running or done again" do
      manager.send(:write_template_state, "ct1", {"state" => "building"})
      build_unit(active: true)
      expect(manager.build_template("ct1", root_image: "root", data_image: "pgdata", memory_mib: 384, vcpus: 1, ch_version: "53.0")).to eq({"state" => "building"})
      manager.send(:write_template_state, "ct1", {"state" => "ready"})
      expect(manager.build_template("ct1", root_image: "root", data_image: "pgdata", memory_mib: 384, vcpus: 1, ch_version: "53.0")).to eq({"state" => "ready"})
    end

    it "fails a build at once on a host without both images" do
      File.unlink(File.join(EmberConfig::IMAGE_ROOT, "pgdata.raw"))
      build_unit(active: false)
      expect(manager.build_template("ct1", root_image: "root", data_image: "pgdata", memory_mib: 384, vcpus: 1, ch_version: "53.0"))
        .to eq({"state" => "failed", "detail" => "missing images: pgdata"})
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "failed", "detail" => "missing images: pgdata"})
    end

    it "refuses an image name or template id that is not a plain name" do
      build_unit(active: false)
      expect { manager.build_template("ct1", root_image: "root,readonly=off", data_image: "pgdata", memory_mib: 384, vcpus: 1, ch_version: "53.0") }
        .to raise_error(RuntimeError, 'bad name "root,readonly=off"')
      expect { manager.delete_template("../ct1") }.to raise_error(RuntimeError, 'bad name "../ct1"')
      expect { described_class.template_payload_file(nil) }.to raise_error(RuntimeError, "bad name nil")
    end

    it "records a build that finished, and drops its payload" do
      manager.send(:write_template_state, "ct1", {"state" => "building"})
      File.write(described_class.template_payload_file("ct1"), JSON.generate({root_image: "root", memory_mib: 384, vcpus: 1, ch_version: "53.0", host: {}}))
      expect(manager).to receive(:build_template_snapshot).with("ct1", root_image: "root", memory_mib: 384, vcpus: 1, ch_version: "53.0")
      manager.run_template_build("ct1")
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "ready"})
      expect(File.exist?(described_class.template_payload_file("ct1"))).to be false
    end

    it "builds one template at a time, as builds share the build slot" do
      FileUtils.mkdir_p(EmberConfig::STATE_DIR)
      File.write(described_class.template_payload_file("ct1"), JSON.generate({root_image: "root", memory_mib: 384, vcpus: 1, ch_version: "53.0", host: {}}))
      lock_path = File.join(EmberConfig::STATE_DIR, "template-build.lock")
      expect(manager).to receive(:build_template_snapshot) do
        File.open(lock_path) { |other| expect(other.flock(File::LOCK_EX | File::LOCK_NB)).to be false }
      end
      manager.run_template_build("ct1")
      File.open(lock_path) { |other| expect(other.flock(File::LOCK_EX | File::LOCK_NB)).to eq(0) }
    end

    it "records a build that failed" do
      FileUtils.mkdir_p(EmberConfig::STATE_DIR)
      File.write(described_class.template_payload_file("ct1"), "{}")
      expect(manager).to receive(:build_template_snapshot).and_raise("guest never quiesced")
      expect { manager.run_template_build("ct1") }.to output(/template build ct1 failed: guest never quiesced/).to_stderr
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "failed", "detail" => "guest never quiesced"})
    end

    it "deletes a template and forgets its state" do
      manager.send(:write_template_state, "ct1", {"state" => "ready"})
      build_unit(active: false)
      expect(manager.delete_template("ct1")).to eq({"deleted" => true})
      build_unit(active: false)
      expect(manager.template_status("ct1")).to eq({"state" => "absent"})
    end

    it "deletes what a build left behind" do
      manager.send(:write_template_state, "ct1", {"state" => "failed"})
      File.write(described_class.template_payload_file("ct1"), "{}")
      FileUtils.mkdir_p(File.join(EmberConfig.template_dir("ct1"), "sub"))
      build_unit(active: false)
      manager.delete_template("ct1")
      expect(Dir.children(EmberConfig::STATE_DIR)).not_to include("template-ct1.json", "template-ct1-payload.json")
      expect(File.exist?(EmberConfig.template_dir("ct1"))).to be false
    end

    it "says so when it cannot delete a template" do
      FileUtils.mkdir_p(EmberConfig.template_dir("ct1"))
      build_unit(active: false)
      expect(FileUtils).to receive(:rm_r).and_raise(Errno::EROFS)
      expect { manager.delete_template("ct1") }.to raise_error(Errno::EROFS)
    end

    it "stops a build still running before deleting what it made" do
      manager.send(:write_template_state, "ct1", {"state" => "building"})
      build_unit(active: true)
      expect(manager).to receive(:_run_command).with("systemctl", "stop", "ember-template-ct1.service")
      expect(manager.delete_template("ct1")).to eq({"deleted" => true})
      expect(File.exist?(manager.send(:template_state_file, "ct1"))).to be false
    end

    it "builds in a slot past the ones embers use" do
      slot = manager.send(:build_slot)
      expect(slot.index).to eq(3)
      expect(slot.name).to eq("emslot0003")
    end

    describe "#build_template_snapshot" do
      let(:build_slot) { instance_double(Slot, name: "emslot0003", dir: "/vm/emslot0003") }

      before do
        allow(manager).to receive(:build_slot).and_return(build_slot)
        allow(build_slot).to receive_messages(ready?: true, create: nil)
        allow(vm).to receive_messages(boot: nil, wait_serial: true, pause_vm: nil, snapshot: nil, shutdown: nil, save_snapshot: nil)
        allow(manager).to receive(:sleep)
      end

      it "clears the slot, boots cold, waits for the guest to say it has settled, snapshots, shuts the VM down, and saves the snapshot" do
        expect(vm).to receive(:shutdown).ordered
        expect(vm).to receive(:boot).with(root_image: File.join(EmberConfig::IMAGE_ROOT, "root.raw"), memory_mib: 384, vcpus: 1).ordered
        expect(vm).to receive(:wait_serial).with("CELL-TEMPLATE-READY", timeout: 300).ordered
        expect(vm).to receive(:pause_vm).ordered
        expect(vm).to receive(:snapshot).with(no_args).ordered
        expect(vm).to receive(:shutdown).ordered
        expect(vm).to receive(:save_snapshot).with(EmberConfig.template_dir("ct1")).ordered
        manager.send(:build_template_snapshot, "ct1", root_image: "root", memory_mib: 384, vcpus: 1, ch_version: "53.0")
      end

      it "builds the slot if it is not there yet" do
        allow(build_slot).to receive(:ready?).and_return(false)
        expect(build_slot).to receive(:create).with(no_args)
        manager.send(:build_template_snapshot, "ct1", root_image: "root", memory_mib: 384, vcpus: 1, ch_version: "53.0")
      end

      it "shuts the VM down even when the build fails" do
        expect(vm).to receive(:boot).and_raise("no such image")
        expect(vm).to receive(:shutdown).twice
        expect(vm).not_to receive(:save_snapshot)
        expect { manager.send(:build_template_snapshot, "ct1", root_image: "r", memory_mib: 1, vcpus: 1, ch_version: "53.0") }
          .to raise_error(RuntimeError, /no such image/)
      end
    end
  end
end

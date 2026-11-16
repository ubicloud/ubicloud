# frozen_string_literal: true

require_relative "../model/spec_helper"
require "open3"

RSpec.describe Prog::RepairSystemdUnitDir do
  subject(:nx) { described_class.new(st) }

  let(:vm_host) { create_vm_host(location_id: Location::GITHUB_RUNNERS_ID) }
  let(:st) { Strand.create(prog: "RepairSystemdUnitDir", label: "start", stack: [{"subject_id" => vm_host.id}]) }
  let(:sshable) { nx.sshable }
  let(:journal_cmd) { "sudo journalctl -u repair_systemd_unit_dir -o cat --no-pager -n 50" }
  let(:host_strand) { Strand.create_with_id(vm_host, prog: "Vm::HostNexus", label: "wait") }

  before { host_strand }

  def mark_host
    Semaphore.incr(vm_host.id, :repair_systemd_unit_dir, wake: false)
  end

  def host_marked?
    vm_host.repair_systemd_unit_dir_set?(cached: false)
  end

  describe "VM_UNIT_PATTERN" do
    def grep_vm_units(names, exitstatus:)
      out, status = Open3.capture2("grep", "-E", described_class::VM_UNIT_PATTERN, stdin_data: names.join("\n") + "\n")
      expect(status.exitstatus).to eq(exitstatus)
      out.lines(chomp: true)
    end

    it "matches the units and slices of VMs, prep units and partly written units" do
      names = %w[
        vm0a1b2c.service vm0a1b2c-dnsmasq.service vm0a1b2c-0-storage.service vm0a1b2c-metrics.service
        vm0a1b2c-vcpu-pin.service vm0a1b2c-metadata-endpoint.service standard_vm0a1b2c.slice
        premium_vm3d4e5f.slice burstable_vmzyxw98.slice prep_vm0a1b2c.service standard_vm0a1b2c.slice.tmp
      ]
      expect(grep_vm_units(names, exitstatus: 0)).to eq(names)
    end

    it "matches none of the units of a runner host without VMs" do
      names = %w[
        cloud-final.service.wants dbus-org.freedesktop.resolve1.service dbus-org.freedesktop.thermald.service
        dbus-org.freedesktop.timesync1.service default.target.wants display-manager.service.wants
        emergency.target.wants final.target.wants fstrim.service.d fstrim.timer.d getty.target.wants
        getty@tty1.service.d hibernate.target.wants hybrid-sleep.target.wants iscsi.service logrotate.timer.d
        mdcheck_start.timer.d mdmonitor.service.wants ModemManager multi-user.target.wants
        network-online.target.wants node_exporter.service nvme-write-metrics.service nvme-write-metrics.timer
        oem-config.service.wants open-vm-tools.service.requires packet-loss-probe.service packet-loss-probe.timer
        paths.target.wants rescue.target.wants sleep.target.wants smartd.service sockets.target.wants
        ssh.service.requires suspend.target.wants suspend-then-hibernate.target.wants sysinit.target.wants
        syslog.service sysstat-collect.timer.d sysstat.service.wants timers.target.wants vmhost-metrics.service
        vmhost-metrics.timer vmtoolsd.service
      ]
      expect(grep_vm_units(names, exitstatus: 1)).to eq([])
    end
  end

  describe "#start" do
    it "exits without draining when the directory is small" do
      expect(sshable).to receive(:_cmd).with("stat -c %s /etc/systemd/system").and_return("4096\n")
      expect { nx.start }.to exit({"msg" => "no leak"})
      expect(vm_host.reload.allocation_state).to eq("accepting")
      expect(host_marked?).to be false
    end

    it "marks the host without waking HostNexus and waits for the host to drain when the directory is large" do
      host_strand.update(schedule: Time.now + 60 * 60)
      expect(sshable).to receive(:_cmd).with("stat -c %s /etc/systemd/system").and_return("#{described_class::LEAK_MIN_DIR_BYTES}\n")
      expect { nx.start }.to hop("wait_drained")
      expect(host_marked?).to be true
      expect(host_strand.reload.schedule).to be > Time.now
    end
  end

  describe "#wait_drained" do
    it "drains an accepting host and remembers that it was accepting" do
      create_vm(vm_host_id: vm_host.id)
      expect { nx.wait_drained }.to nap(60)
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(frame_value(nx, "accepting_before_repair")).to be true
    end

    it "leaves a draining host as it is" do
      vm_host.update(allocation_state: "draining")
      create_vm(vm_host_id: vm_host.id)
      expect { nx.wait_drained }.to nap(60)
      expect(vm_host.reload.allocation_state).to eq("draining")
      expect(frame_value(nx, "accepting_before_repair")).to be_nil
    end

    it "naps while the host has slices" do
      vm_host.update(allocation_state: "draining")
      create_vm_host_slice(vm_host_id: vm_host.id)
      expect { nx.wait_drained }.to nap(60)
    end

    it "naps while HostNexus is not in wait" do
      vm_host.update(allocation_state: "draining")
      host_strand.update(label: "patch")
      expect { nx.wait_drained }.to nap(60)
    end

    it "naps while HostNexus has a patch or reboot to do" do
      vm_host.update(allocation_state: "draining")
      Semaphore.incr(host_strand.id, "patch")
      expect { nx.wait_drained }.to nap(60)
    end

    it "starts the repair under a deadline once the host is empty and HostNexus is idle" do
      vm_host.update(allocation_state: "draining")
      Semaphore.incr(host_strand.id, "checkup")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run repair_systemd_unit_dir sudo bash -s", stdin: described_class::SCRIPT, log: :on_error_or_slow)
      expect { nx.wait_drained }.to hop("repair")
      expect(nx.deadline_at).not_to be_nil
    end

    it "puts a host that was accepting back into rotation when cancelled" do
      vm_host.update(allocation_state: "draining")
      refresh_frame(nx, new_values: {"accepting_before_repair" => true})
      mark_host
      nx.incr_cancel
      expect { nx.wait_drained }.to exit({"msg" => "cancelled"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("accepting")
    end

    it "leaves a host that was draining before as it is when cancelled" do
      vm_host.update(allocation_state: "draining")
      mark_host
      nx.incr_cancel
      expect { nx.wait_drained }.to exit({"msg" => "cancelled"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("draining")
    end
  end

  describe "#repair" do
    before do
      vm_host.update(allocation_state: "draining")
      mark_host
    end

    def expect_check(state)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check repair_systemd_unit_dir").and_return(state)
    end

    it "naps while the repair runs" do
      expect_check("InProgress")
      expect { nx.repair }.to nap(15)
      expect(host_marked?).to be true
    end

    it "exits with the last result and puts the host back into rotation when the repair succeeds" do
      refresh_frame(nx, new_values: {"accepting_before_repair" => true})
      expect_check("Succeeded")
      expect(sshable).to receive(:_cmd).with(journal_cmd).and_return("repair failed: earlier run\nrepaired: small\nother output\n")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean repair_systemd_unit_dir")
      expect { nx.repair }.to exit({"msg" => "repaired: small"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("accepting")
    end

    it "keeps a host that was draining before draining when the repair succeeds" do
      expect_check("Succeeded")
      expect(sshable).to receive(:_cmd).with(journal_cmd).and_return("repaired: small\n")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean repair_systemd_unit_dir")
      expect { nx.repair }.to exit({"msg" => "repaired: small"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "exits with the failure, cleans up the unit and keeps the host draining when the repair fails" do
      refresh_frame(nx, new_values: {"accepting_before_repair" => true})
      expect_check("Failed")
      expect(sshable).to receive(:_cmd).with(journal_cmd).and_return("repair failed: stale VM units\n")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean repair_systemd_unit_dir")
      expect { nx.repair }.to exit({"msg" => "repair failed: stale VM units"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("draining")
    end

    it "exits with a failure when the journal has no result" do
      expect_check("Failed")
      expect(sshable).to receive(:_cmd).with(journal_cmd).and_return("Killed\n")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean repair_systemd_unit_dir")
      expect { nx.repair }.to exit({"msg" => "repair failed: no result in the journal"})
      expect(host_marked?).to be false
    end

    it "exits with a failure when the unit is gone" do
      expect_check("NotStarted")
      expect { nx.repair }.to exit({"msg" => "repair failed: unit is NotStarted"})
      expect(host_marked?).to be false
      expect(vm_host.reload.allocation_state).to eq("draining")
    end
  end
end

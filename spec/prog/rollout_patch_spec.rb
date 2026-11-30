# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::RolloutPatch do
  subject(:nx) { described_class.new(st) }

  let(:hosts) {
    Array.new(3) do
      host = create_vm_host(os_version: "ubuntu-24.04")
      Strand.create_with_id(host, prog: "Vm::HostNexus", label: "wait", stack: [{}])
      host
    end
  }
  let(:host_ids) { hosts.map(&:id) }
  let(:st) { described_class.assemble(vm_host_ids: host_ids, concurrency: 2) }
  let(:version) { Prog::Vm::HostNexus::CUSTOM_KERNELS.keys.first.last }

  def patch_semaphores
    Semaphore.where(name: "patch").select_order_map(:strand_id)
  end

  def frame
    nx.strand.stack.first.slice("todo", "in_progress", "completed", "failed")
  end

  def set_frame(todo: [], in_progress: [], custom_kernel_version: nil)
    refresh_frame(nx, new_values: {"todo" => todo.dup, "in_progress" => in_progress.dup, "custom_kernel_version" => custom_kernel_version})
  end

  def expect_signature(host, signature)
    expect(VmHost).to receive(:[]).with(host.id).and_return(host)
    expect(host.sshable).to receive(:_cmd).with("cat /proc/version_signature").and_return(signature)
  end

  describe ".assemble" do
    it "creates a strand that patches the hosts" do
      expect(st.prog).to eq("RolloutPatch")
      expect(st.label).to eq("wait")
      expect(st.stack).to eq([{
        "todo" => host_ids,
        "in_progress" => [],
        "completed" => [],
        "failed" => {},
        "concurrency" => 2,
        "custom_kernel_version" => nil,
        "started_by" => nil,
      }])
    end

    it "accepts a custom kernel and started_by" do
      st = described_class.assemble(vm_host_ids: host_ids, concurrency: 2, custom_kernel_version: version, started_by: "admin")
      expect(st.stack.first.values_at("custom_kernel_version", "started_by")).to eq([version, "admin"])
    end

    it "accepts false to go back to the stock kernel" do
      st = described_class.assemble(vm_host_ids: host_ids, concurrency: 2, custom_kernel_version: false)
      expect(st.stack.first["custom_kernel_version"]).to be(false)
    end

    it "removes duplicate ids" do
      st = described_class.assemble(vm_host_ids: host_ids + host_ids.first(1), concurrency: 2)
      expect(st.stack.first["todo"]).to eq(host_ids)
    end

    it "fails for an unknown id" do
      expect {
        described_class.assemble(vm_host_ids: host_ids + [VmHost.generate_uuid], concurrency: 2)
      }.to raise_error(RuntimeError, "vm_host_ids must be ids of existing hosts")
    end

    it "fails if a host has no entry for the custom kernel" do
      hosts.last.update(arch: "arm64")
      expect {
        described_class.assemble(vm_host_ids: host_ids, concurrency: 2, custom_kernel_version: version)
      }.to raise_error(RuntimeError, "No custom kernel #{version} for ubuntu-24.04 arm64")
      expect(Strand.where(prog: "RolloutPatch").count).to eq(0)
    end
  end

  describe "#wait" do
    it "starts the patch on as many hosts as the concurrency" do
      expect { nx.wait }.to nap(60)
      expect(patch_semaphores).to eq(host_ids.first(2).sort)
      expect(frame).to eq("todo" => host_ids.last(1), "in_progress" => host_ids.first(2), "completed" => [], "failed" => {})
      expect(Strand.where(id: host_ids).select_map(:stack)).to all(eq([{}]))
    end

    it "sets the custom kernel version on the started hosts" do
      set_frame(todo: host_ids, custom_kernel_version: version)
      expect { nx.wait }.to nap(60)
      expect(host_ids.map { Prog::Vm::HostNexus.custom_kernel_version(it) }).to eq([version, version, nil])
    end

    it "sets false on the started hosts to go back to the stock kernel" do
      set_frame(todo: host_ids, custom_kernel_version: false)
      expect { nx.wait }.to nap(60)
      expect(host_ids.map { Prog::Vm::HostNexus.custom_kernel_version(it) }).to eq([false, false, nil])
    end

    it "skips hosts that are not idle" do
      VmHost.incr_graceful_reboot(host_ids[0])
      Strand.where(id: host_ids[1]).update(label: "reboot")

      expect { nx.wait }.to nap(60)
      expect(patch_semaphores).to eq(host_ids.last(1))
      expect(frame).to eq("todo" => host_ids.first(2), "in_progress" => host_ids.last(1), "completed" => [], "failed" => {})
    end

    it "starts no host when no host is idle" do
      set_frame(todo: host_ids.last(1))
      VmHost.incr_graceful_reboot(host_ids[2])

      expect { nx.wait }.to nap(60)
      expect(patch_semaphores).to eq([])
      expect(frame).to eq("todo" => host_ids.last(1), "in_progress" => [], "completed" => [], "failed" => {})
    end

    it "waits while the hosts are patched" do
      set_frame(todo: host_ids.last(1), in_progress: host_ids.first(2))
      VmHost.incr_patch(host_ids[0])
      Strand.where(id: host_ids[1]).update(label: "reboot")

      expect { nx.wait }.to nap(60)
      expect(frame).to eq("todo" => host_ids.last(1), "in_progress" => host_ids.first(2), "completed" => [], "failed" => {})
      expect(patch_semaphores).to eq(host_ids.first(1))
    end

    it "completes a patched host and starts the next host" do
      set_frame(todo: host_ids.last(1), in_progress: host_ids.first(2))
      VmHost.incr_patch(host_ids[1])

      expect { nx.wait }.to nap(60)
      expect(frame).to eq("todo" => [], "in_progress" => host_ids.drop(1), "completed" => host_ids.first(1), "failed" => {})
      expect(patch_semaphores).to eq(host_ids.drop(1).sort)
    end

    it "completes a host that runs the custom kernel" do
      set_frame(in_progress: host_ids.first(1), custom_kernel_version: version)
      expect_signature(hosts[0], "Ubuntu #{version}-generic 6.8.12\n")

      expect { nx.wait }.to exit({"msg" => "rollout completed"})
    end

    it "completes a host that went back to the stock kernel" do
      set_frame(todo: host_ids.last(1), in_progress: host_ids.first(1), custom_kernel_version: false)
      expect_signature(hosts[0], "Ubuntu 6.8.0-151.151-generic 6.8.12\n")

      expect { nx.wait }.to nap(60)
      expect(frame).to eq("todo" => [], "in_progress" => host_ids.last(1), "completed" => host_ids.first(1), "failed" => {})
    end

    it "pages and pauses when a host runs another kernel" do
      set_frame(todo: host_ids.last(1), in_progress: host_ids.first(1), custom_kernel_version: version)
      expect_signature(hosts[0], "Ubuntu 6.8.0-151.151-generic 6.8.12\n")

      expect { nx.wait }.to nap(60 * 60)
      msg = "vm host runs an unexpected kernel: Ubuntu 6.8.0-151.151-generic 6.8.12"
      expect(frame).to eq("todo" => host_ids.last(1), "in_progress" => [], "completed" => [], "failed" => {host_ids[0] => msg})
      expect(nx.pause_set?).to be(true)
      expect(patch_semaphores).to eq([])
      page = Page.first
      expect([page.summary, page.severity]).to eq(["#{hosts[0].ubid} failed in patch rollout: #{msg}", "warning"])
      expect(page.details).to eq("related_resources" => [st.ubid, hosts[0].ubid])
    end

    it "fails a host that still runs a custom kernel after going back" do
      set_frame(in_progress: host_ids.first(1), custom_kernel_version: false)
      expect_signature(hosts[0], "Ubuntu #{version}-generic 6.8.12\n")

      expect { nx.wait }.to nap(60 * 60)
      expect(frame["failed"]).to eq(host_ids[0] => "vm host runs an unexpected kernel: Ubuntu #{version}-generic 6.8.12")
    end

    it "fails and pauses without another page for a host whose deadline paged" do
      set_frame(in_progress: host_ids.first(1))
      Strand.where(id: host_ids[0]).update(label: "reboot", stack: Sequel.pg_jsonb_wrap([{"deadline_target" => "wait", "deadline_notified" => true}]))

      expect { nx.wait }.to nap(60 * 60)
      expect(frame["failed"]).to eq(host_ids[0] => "vm host did not finish the patch within deadline")
      expect(nx.pause_set?).to be(true)
      expect(Page.all).to eq([])
    end

    it "does not add another pause semaphore when already paused" do
      nx.incr_pause
      set_frame(in_progress: host_ids.first(1))
      Strand.where(id: host_ids[0]).update(label: "reboot", stack: Sequel.pg_jsonb_wrap([{"deadline_target" => "wait", "deadline_notified" => true}]))

      expect { nx.wait }.to nap(60 * 60)
      expect(Semaphore.where(strand_id: st.id).select_map(:name)).to eq(["pause"])
    end

    it "drops a started host that is deleted" do
      set_frame(todo: host_ids.last(1), in_progress: host_ids.first(1))
      Strand.where(id: host_ids[0]).destroy

      expect { nx.wait }.to nap(60)
      expect(frame).to eq("todo" => [], "in_progress" => host_ids.last(1), "completed" => [], "failed" => {})
      expect(Page.count).to eq(0)
    end

    it "drops a host that is deleted before it starts" do
      Strand.where(id: host_ids[1]).destroy

      expect { nx.wait }.to nap(60)
      expect(frame).to eq("todo" => [], "in_progress" => [host_ids[0], host_ids[2]], "completed" => [], "failed" => {})
      expect(patch_semaphores).to eq([host_ids[0], host_ids[2]].sort)
    end

    it "does not start new hosts when paused" do
      nx.incr_pause
      expect { nx.wait }.to nap(60 * 60)
      expect(patch_semaphores).to eq([])
    end

    it "pops when destroy is set" do
      nx.incr_destroy
      expect { nx.wait }.to exit({"msg" => "rollout cancelled"})
    end
  end
end

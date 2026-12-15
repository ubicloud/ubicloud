# frozen_string_literal: true

require_relative "../../model/spec_helper"

# Proves the host row lock in Prog::Vm::HostNexus#prep_reinstall_os waits
# for an in-flight allocation before reading the VM set.
RSpec.describe Prog::Vm::HostNexus, :no_db_transaction do
  before { @skip_leaked_thread_check = true }

  let(:host_id) { described_class.assemble("192.168.1.234").id }
  let(:project) { Project.create(name: "host-nexus-concurrency") }

  after do
    DB.transaction do
      DB[:strand].where(id: host_id).delete
      DB[:vm].where(vm_host_id: host_id).delete
      DB[:deleted_record].where(record_id: DB[:storage_device].where(vm_host_id: host_id).select(:id)).delete
      DB[:assigned_host_address].where(host_id:).delete
      DB[:address].where(routed_to_host_id: host_id).delete
      DB[:storage_device].where(vm_host_id: host_id).delete
      DB[:vm_host].where(id: host_id).delete
      DB[:sshable].where(id: host_id).delete
      DB[:project].where(id: project.id).delete
    end
  end

  it "blocks the reinstall on an in-flight allocation's host row lock" do
    host = VmHost[host_id]
    project_id = project.id
    host.update(allocation_state: "accepting")
    StorageDevice.create(vm_host_id: host.id, name: "DEFAULT", total_storage_gib: 100, available_storage_gib: 100, unix_device_list: ["wwn-concurrency"])
    Strand[host.id].update(label: "prep_reinstall_os")

    t1_has_lock = Queue.new
    t1_may_release = Queue.new
    t1_error = nil
    t2_error = nil

    t1 = Thread.new do
      DB.transaction do
        VmHost.dataset.for_no_key_update.skip_locked.first(id: host.id)
        create_vm(vm_host_id: host.id, project_id:)
        t1_has_lock.push(DB.get(Sequel.function(:pg_backend_pid)))
        expect(t1_may_release.pop(timeout: 5)).to be true
      end
    rescue => e
      t1_error = e
    end

    begin
      t1_pid = t1_has_lock.pop(timeout: 5)
      expect(t1_pid).to be_a(Integer)

      t2_pid_queue = Queue.new
      t2 = Thread.new do
        DB.synchronize do
          t2_pid_queue.push(DB.get(Sequel.function(:pg_backend_pid)))
          Strand[host.id].run
        end
      rescue => e
        t2_error = e
      end

      t2_pid = t2_pid_queue.pop(timeout: 5)
      expect(t2_pid).to be_a(Integer)
      blocking = lambda { DB.get(Sequel.function(:pg_blocking_pids, t2_pid)).to_a }
      500.times do
        break if blocking.call == [t1_pid]
        sleep 0.01
      end
      expect(blocking.call).to eq([t1_pid])

      t1_may_release.push(true)
      expect(t1.join(5)).to eq(t1)
      expect(t2.join(5)).to eq(t2)
    ensure
      t1_may_release.push(true) if t1.alive?
      [t1, t2].each do |t|
        next unless t&.alive?
        t.kill
        t.join
      end
    end

    expect(t1_error).to be_nil
    expect(t2_error).to be_nil
    expect(Strand[host.id].label).to eq("prep_reinstall_os")
    expect(host.reload.allocation_state).to eq("draining")
    expect(StorageDevice.where(vm_host_id: host.id).count).to eq(1)
  end
end

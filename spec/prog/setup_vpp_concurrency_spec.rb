# frozen_string_literal: true

require_relative "../model/spec_helper"

# The reservation must decide on the host row as the allocator left it,
# which takes the same row lock. This needs two real DB connections, so it
# opts out of the wrapping rollback-only transaction and cleans up its own
# committed rows.
RSpec.describe Prog::SetupVpp, :no_db_transaction do
  let(:vm_host) {
    create_vm_host(os_version: "ubuntu-24.04", arch: "x64", accepts_slices: true, total_cores: 4, total_cpus: 8, used_cores: 1)
  }

  before do
    @skip_leaked_thread_check = true
    (0..7).each do |cpu_number|
      VmHostCpu.create(
        vm_host_id: vm_host.id,
        cpu_number:,
        core_number: cpu_number % 4,
        io: cpu_number % 4 == 0,
      )
    end
  end

  after do
    DB[:vm_host_cpu].where(vm_host_id: vm_host.id).delete
    DB[:vm_host].where(id: vm_host.id).delete
    DB[:sshable].where(id: vm_host.id).delete
  end

  it "waits for an allocation holding the host row and decides on what it committed" do
    prog = described_class.new(Strand.new(stack: [{"subject_id" => vm_host.id, "enable" => true}], prog: "SetupVpp"))
    ready = Queue.new
    release = Queue.new

    holder = Thread.new do
      DB.transaction do
        VmHost.dataset.for_no_key_update.where(id: vm_host.id).all
        VmHost.where(id: vm_host.id).update(used_cores: 2)
        ready.push(true)
        release.pop
      end
    end

    releaser = nil
    begin
      raise "holder never locked the host row" unless ready.pop(timeout: 10)

      releaser = Thread.new do
        Thread.current.abort_on_exception = true
        deadline = Time.now + 10
        until DB.synchronize { DB[:pg_stat_activity].where(datname: Sequel.function(:current_database), wait_event_type: "Lock").count > 0 }
          raise "reserve_cpus never waited on the host lock" if Time.now > deadline

          sleep 0.05
        end
        release.push(true)
      end

      DB.transaction do
        expect { prog.reserve_cpus }.to hop("install")
      end
    ensure
      release.push(true)
      holder.join(5)
      releaser&.join(5)
    end

    expect(vm_host.reload.used_cores).to eq(3)
    expect(VmHostCpu.where(vm_host_id: vm_host.id, vpp: true).select_order_map(:cpu_number)).to eq([3, 7])
  end
end

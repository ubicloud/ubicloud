# frozen_string_literal: true

require_relative "spec_helper"

# Writers of the location switch take FOR NO KEY UPDATE and readers take
# FOR SHARE. Checking that agreement needs two real DB connections, so this
# opts out of the wrapping rollback-only transaction and cleans up its own
# committed rows.
RSpec.describe Location, :no_db_transaction do
  let(:location) {
    described_class.create(name: "vpp-lock-test", display_name: "vpp-lock-test", ui_name: "vpp-lock-test", visible: false, provider: "hetzner")
  }
  let(:project) { Project.create(name: "vpp-lock-test-project") }

  before do
    @skip_leaked_thread_check = true
    location
    project
  end

  after do
    DB.transaction do
      subnet_ids = DB[:private_subnet].where(location_id: location.id).select_map(:id)
      firewall_ids = DB[:firewall].where(location_id: location.id).select_map(:id)
      unless subnet_ids.empty?
        DB[:nic].where(private_subnet_id: subnet_ids).delete
        DB[:firewalls_private_subnets].where(private_subnet_id: subnet_ids).delete
        DB[:strand].where(id: subnet_ids).delete
      end
      unless firewall_ids.empty?
        DB[:firewall_rule].where(firewall_id: firewall_ids).delete
        DB[:firewalls_private_subnets].where(firewall_id: firewall_ids).delete
        DB[:firewall].where(id: firewall_ids).delete
      end
      DB[:private_subnet].where(id: subnet_ids).delete unless subnet_ids.empty?

      host_ids = DB[:vm_host].where(location_id: location.id).select_map(:id)
      unless host_ids.empty?
        DB[:vm_host_cpu].where(vm_host_id: host_ids).delete
        DB[:vm_host].where(id: host_ids).delete
        DB[:sshable].where(id: host_ids).delete
      end

      DB[:location].where(id: location.id).delete
      DB[:project].where(id: project.id).delete
    end
  end

  def with_location_held(style, held)
    ready = Queue.new
    release = Queue.new

    holder = Thread.new do
      DB.transaction do
        Location.where(id: location.id).lock_style(style).all
        held.call
        ready.push(true)
        release.pop
      end
    end

    releaser = nil
    begin
      raise "holder never locked the location row" unless ready.pop(timeout: 10)

      releaser = Thread.new do
        Thread.current.abort_on_exception = true
        deadline = Time.now + 10
        until DB.synchronize { DB[:pg_stat_activity].where(datname: Sequel.function(:current_database), wait_event_type: "Lock").count > 0 }
          raise "the block never waited on the location lock" if Time.now > deadline

          sleep 0.05
        end
        release.push(true)
      end

      DB.transaction(rollback: :always) do
        yield
      end
    ensure
      release.push(true)
      holder.join(5)
      releaser&.kill
      releaser&.join(5)
    end
  end

  if Config.unfrozen_test?
    it "waits for a reader holding the location row before enabling" do
      stub_const("Prog::SetupVpp::TRAFFIC_VERSIONS", ["26.10-ubi1"])
      host = nil

      with_location_held(:share, -> { host = create_vm_host(location_id: location.id) }) do
        expect { location.enable_vpp_subnets }.to raise_error(CloverError, /#{host.ubid}/)
      end

      expect(location.reload.vpp_subnets).to be false
    end
  end

  it "refuses to disable while a subnet is being created in the location" do
    location.update(vpp_subnets: true)

    with_location_held(:share, -> { PrivateSubnet.create(name: "vpp-lock-ps", location_id: location.id, project_id: project.id, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "10.0.0.0/26", state: "waiting", vpp: true) }) do
      expect { location.disable_vpp_subnets }.to raise_error(CloverError, "Cannot disable VPP subnets in vpp-lock-test: it still has VPP subnets")
    end

    expect(location.reload.vpp_subnets).to be true
  end

  it "sees the switch turned off while a subnet is being created" do
    location.update(vpp_subnets: true)
    project.set_ff_vpp_subnets(true)

    with_location_held(:no_key_update, -> { described_class.where(id: location.id).update(vpp_subnets: false) }) do
      expect(Prog::Vnet::SubnetNexus.assemble(project.id, location_id: location.id).subject.vpp).to be false
    end
  end
end

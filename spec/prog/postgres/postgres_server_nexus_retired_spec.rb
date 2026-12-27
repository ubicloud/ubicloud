# frozen_string_literal: true

require_relative "spec_helper"

# A server that was replaced as the primary, and is kept until its successor has
# its standbys.
RSpec.describe Prog::Postgres::PostgresServerNexus do
  subject(:nx) { described_class.new(retired.strand) }

  let(:project) { Project.create(name: "test-project") }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_server) {
    server = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline)
    server.strand.update(label: "wait")
    server
  }
  let(:retired) { create_retired }
  let(:sshable) { nx.postgres_server.vm.sshable }
  let(:primary_sshable) { nx.resource.representative_server.vm.sshable }
  let(:blocked_page) { Page.from_tag_parts("PGFailoverBlocked", postgres_resource.id) }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
    enable_sync_replication
    postgres_server
  end

  def create_retired(label: "wait_locked_out", frame: {"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "pg_stop"})
    server = create_standby(label:, synchronization_status: "catching_up")
    server.incr_retired
    server.strand.update(stack: [frame])
    server
  end

  describe "while its successor lacks standbys" do
    it "is kept, with its VM stopped only if Postgres on it is not" do
      expect { nx.wait_locked_out }.to nap(5)
      expect(retired.vm.stop_set?).to be false

      retired.vm.update(vm_host_id: create_vm_host(location_id:).id)
      retired.strand.update(stack: [{"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "host_routing", "deadline_target" => "backfill_wal_archive", "deadline_at" => Time.now.to_s}])
      nx = described_class.new(retired.strand)
      expect { nx.wait_locked_out }.to nap(5)
      expect(retired.vm.stop_set?(cached: false)).to be true
      expect(nx.retired_vm_stopped).to be true
      expect(nx.deadline_target).to be_nil

      retired.vm.decr_stop
      expect { nx.wait_locked_out }.to nap(5)
      expect(retired.vm.stop_set?(cached: false)).to be false
    end

    it "has its VM stopped even if a start is still pending from a return that was given up" do
      retired.vm.update(vm_host_id: create_vm_host(location_id:).id)
      retired.vm.incr_start
      retired.strand.update(stack: [{"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "host_routing", "return_failed" => true}])
      expect { described_class.new(retired.strand).wait_locked_out }.to nap(5)
      expect([retired.vm.start_set?(cached: false), retired.vm.stop_set?(cached: false)]).to eq([false, true])
    end

    it "is kept after a planned failover, and does not go back to service by itself" do
      retired.strand.update(label: "wait_in_fence", stack: [{}])
      retired.incr_unfence
      expect { nx.wait_in_fence }.to nap(5)
      expect(retired.destroy_set?(cached: false)).to be false
    end

    it "is left to the deletion of its resource, which may need its WAL" do
      retired.strand.update(stack: [{"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "host_routing"}])
      postgres_resource.incr_destroying
      expect { nx.wait_locked_out }.to nap(5)
      expect([retired.destroy_set?(cached: false), retired.vm.stop_set?]).to eq([false, false])
    end

    it "is destroyed if a new standby has not found a place for a while" do
      retired.vm.update(vm_host_id: create_vm_host(location_id:).id)
      standby = create_standby(label: "start", synchronization_status: "catching_up")
      standby.vm.incr_waiting_for_capacity
      expect { nx.wait_locked_out }.to nap(5)

      standby.update(created_at: Time.now - 6 * 60)
      expect { described_class.new(retired.strand).wait_locked_out }.to nap(0)
      expect(retired.destroy_set?(cached: false)).to be true
    end

    it "waits for the destruction of its resource like any other server" do
      expect(nx).to receive(:resource).and_return(nil).at_least(:once)
      expect { nx.wait_locked_out }.to nap(24 * 60 * 60)
      expect { nx.wait_in_fence }.to nap(60)
    end

    it "is locked out again until that succeeds if a return was given up" do
      retired.strand.update(stack: [{"locked_out" => true, "return_failed" => true}])
      child = Strand.create(parent_id: retired.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => "pg_stop"}])
      expect { nx.wait_locked_out }.to nap(5)
      child.destroy
      expect { nx.wait_locked_out }.to hop("lockout")
      expect(postgres_resource.ongoing_failover?).to be false
      retired.strand.update(label: "wait_lockout_attempt")
      expect(PostgresResource[postgres_resource.id].ongoing_failover?).to be false
      expect(postgres_resource.committed_take_over_servers_dataset.count).to eq(0)
    end

    it "is named to the operator whenever a failover is held" do
      retired
      PostgresResource[postgres_resource.id].page_failover_blocked("no standby is ready")
      expect(blocked_page.summary).to end_with("no standby is ready. The previous primary #{retired.ubid} is kept. Set force_take_over on it to go back to it without what #{postgres_server.ubid} has written since it took over. #{postgres_server.ubid} is deleted then")
      retired.strand.update(stack: [{"return_failed" => true}])
      PostgresResource[postgres_resource.id].page_failover_blocked("no standby is ready")
      expect(blocked_page.reload.summary).to end_with("This was tried already, but #{retired.ubid} did not answer for 3 minutes")
    end
  end

  describe "once its successor has standbys" do
    let!(:standbys) { [create_standby, create_standby] }

    def expect_streaming(standby, result = "#{standby.ubid}\n")
      expect(primary_sshable).to receive(:_cmd).with(/psql/, stdin: /"application_name" = '#{standby.ubid}'.*"state" = 'streaming'/).and_return(result)
    end

    it "is destroyed if all of them are streaming" do
      standbys.each { expect_streaming(it) }
      expect { nx.wait_locked_out }.to nap(0)
      expect(retired.destroy_set?(cached: false)).to be true
    end

    it "is kept if one is not streaming, or that is not known" do
      ordered = nx.resource.servers.select { it.synchronization_status == "ready" && !it.is_representative }
      expect_streaming(ordered.first, "\n")
      expect { nx.wait_locked_out }.to nap(5)
      expect(primary_sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { nx.wait_locked_out }.to nap(5)
    end

    it "is kept if there are too few" do
      standbys.last.strand.update(label: "wait_catch_up")
      expect { nx.wait_locked_out }.to nap(5)
    end
  end

  it "is not one of the servers that are in use" do
    standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
    server = PostgresServer[postgres_server.id]
    expect(server.replication_child_servers.map(&:id)).to eq([standby.id])
    expect(postgres_resource.target_family_standbys.map(&:id)).to eq([standby.id])
    expect(retired.needs_recycling?).to be true
    expect(retired.display_state).to eq("deleting")
    expect(retired.page_on_sshable_failure?).to be false
    expect(standby.page_on_sshable_failure?).to be true
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    [postgres_server, standby].each { it.vm.update(vcpus: 2, cores: 1) }
    expect(postgres_resource.reload.needs_convergence?).to be false
  end

  it "is left alone by the convergence" do
    strand = Strand.create(prog: "Postgres::ConvergePostgresResource", label: "prune_servers", stack: [{"subject_id" => postgres_resource.id}])
    leftover = create_standby
    leftover.incr_recycle
    retired
    expect { Prog::Postgres::ConvergePostgresResource.new(strand).prune_servers }.to hop("wait_prune_servers")
    expect(leftover.destroy_set?(cached: false)).to be true
    expect(retired.destroy_set?(cached: false)).to be false
  end

  it "is never chosen for a failover without an operator" do
    retired
    expect(PostgresServer[postgres_server.id].failover_target).to be_nil
  end

  describe "that an operator goes back to" do
    let(:sibling) { create_standby }

    before do
      retired.vm.update(vm_host_id: create_vm_host(location_id:).id)
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"locked_out" => true, "lockout_succeeded" => true}])
    end

    def nexus(label, **frame)
      retired.decr_retired
      retired.strand.update(label:, stack: [{"take_over_mode" => "unplanned", **frame.transform_keys(&:to_s)}])
      described_class.new(retired.strand)
    end

    def expect_client_ports(nx, state)
      rule = include("hook forward", "tcp dport { 5432, 6432 } drop")
      expect(nx.vm.vm_host.sshable).to receive(:_cmd).with("sudo ip netns exec #{nx.vm.inhost_name} nft --file -", timeout: 15,
        stdin: start_with("table inet closed_client_ports;\ndelete table inet closed_client_ports;\n").and((state == :closed) ? rule : end_with("ports;\n"))).and_return("").ordered
    end

    def expect_link_up(nx)
      expect_client_ports(nx, :closed)
      expect_host_link_restored(nx.vm)
    end

    def expect_unit_state(sshable, state)
      expect(sshable).to receive(:_cmd).with("systemctl show --property ActiveState --value postgresql@18-main", timeout: 15).and_return("#{state}\n")
    end

    it "goes through the usual take over, from either kind of fence" do
      ["wait_in_fence", "wait_locked_out"].each do |label|
        retired.incr_retired
        retired.incr_force_take_over
        retired.strand.update(label:, stack: [{"return_failed" => true}])
        @nx = nx = described_class.new(Strand[retired.id])
        expect { nx.public_send(label) }.to hop("prepare_for_unplanned_take_over")
        expect([nx.returning, nx.return_failed]).to eq(["stopped", nil])
        expect(retired.retired_set?(cached: false)).to be false
      end
      expect { @nx.wait_representative_lockout }.to hop("return_to_recovery")
      expect(retired.force_take_over_set?(cached: false)).to be false
    end

    it "is kept further if another server takes over" do
      create_standby(label: "taking_over")
      nx = nexus("verify_take_over", returning: "stopped", locked_out: true, lockout_succeeded: true)
      expect { nx.verify_take_over }.to hop("wait_locked_out")
      expect(retired.retired_set?(cached: false)).to be true
      expect(nx.returning).to be_nil
    end

    it "is locked out again if the primary comes back" do
      nx = nexus("wait_representative_lockout", returning: "stopped")
      expect { nx.abandon_take_over }.to hop("lockout")
      expect(retired.retired_set?(cached: false)).to be true
    end

    it "waits for the VM" do
      nx = nexus("return_to_recovery", returning: "stopped", retired_vm_stopped: true)
      expect(nx.vm.vm_host.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { nx.return_to_recovery }.to nap(2)
      expect(nx.return_failing_since).to be_within(5).of(Time.now.to_i)
      expect(retired.vm.start_set?(cached: false)).to be true
      expect(nx.retired_vm_stopped).to be_nil
    end

    it "stops Postgres, which starts together with the VM" do
      nx = nexus("return_to_recovery", returning: "stopped")
      expect_link_up(nx)
      expect_unit_state(nx.vm.sshable, "active")
      expect(nx.vm.sshable).to receive(:d_check).with("stop_postgres").and_return("NotStarted")
      expect(nx.vm.sshable).to receive(:d_run).with("stop_postgres", "sudo", "pg_ctlcluster", "18", "main", "stop", "-m", "fast")
      expect { nx.return_to_recovery }.to nap(2)

      expect_link_up(nx)
      expect_unit_state(nx.vm.sshable, "deactivating")
      expect(nx.vm.sshable).to receive(:d_check).with("stop_postgres").and_return("InProgress")
      expect { nx.return_to_recovery }.to nap(2)
      expect(nx.returning).to eq("stopped")
    end

    it "starts it as a standby that stays on its own timeline" do
      nx = nexus("return_to_recovery", returning: "starting")
      expect(nx.vm.sshable).to receive(:d_check).with("configure_postgres").and_return("NotStarted")
      expect(nx.vm.sshable).to receive(:_cmd).with("sudo -u postgres touch /dat/18/data/standby.signal").and_return("").ordered
      expect(nx.vm.sshable).to receive(:_cmd).with(/\Aecho auto | sudo tee/, timeout: 15).and_return("").ordered
      expect(nx.vm.sshable).to receive(:d_run).with("configure_postgres", "sudo", "postgres/bin/configure", "18", stdin: a_string_including('"recovery_target_timeline":"current"', '"restore_command"', '"primary_conninfo"')).ordered
      expect { nx.return_to_recovery }.to nap(2)
    end

    it "is given up if its VM does not come back" do
      nx = nexus("return_to_recovery", returning: "stopped", locked_out: true, lockout_succeeded: true, fenced_by: "host_routing", return_failing_since: Time.now.to_i - 181)
      expect(nx.vm.vm_host.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { nx.return_to_recovery }.to hop("lockout")
      expect(retired.retired_set?(cached: false)).to be true
      expect([nx.returning, nx.fenced_by, nx.return_failed]).to eq([nil, nil, true])
    end

    it "forgets that it was the primary once it is stopped, also an earlier promotion" do
      retired.update(synchronous_standby_ids: Sequel.pg_array([sibling.id], :uuid), physical_slot_ready_id: postgres_server.id)
      retired.vm.update(vm_host_id: nil)
      nx = nexus("return_to_recovery", returning: "stopped", locked_out: true, lockout_succeeded: true, fenced_by: "pg_stop")
      %w[lockout fence checkup].each { nx.send(:"incr_#{it}") }
      expect_unit_state(nx.vm.sshable, "failed")
      ["stop_postgres", "configure_postgres", "promote_postgres"].each { |unit| expect(nx.vm.sshable).to receive(:d_clean).with(unit) }
      expect { nx.return_to_recovery }.to nap(0)
      expect(nx.returning).to eq("starting")
      expect([nx.locked_out, nx.lockout_succeeded, nx.fenced_by]).to all(be_nil)
      expect(retired.reload).to have_attributes(synchronous_standby_ids: nil, physical_slot_ready_id: nil)
      expect(Semaphore.where(strand_id: retired.id).select_map(:name) & %w[lockout fence checkup]).to be_empty
    end

    it "is promoted once it is in recovery" do
      nx = nexus("return_to_recovery", returning: "starting")
      expect(nx.vm.sshable).to receive(:d_check).with("configure_postgres").and_return("InProgress")
      expect { nx.return_to_recovery }.to nap(2)

      expect(nx.vm.sshable).to receive(:d_check).with("configure_postgres").and_return("Succeeded").at_least(:once)
      expect(nx.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("f,,1/5,00000001\n").twice
      expect_unit_state(nx.vm.sshable, "active")
      expect { nx.return_to_recovery }.to nap(2)

      expect_unit_state(nx.vm.sshable, "failed")
      expect(nx.vm.sshable).to receive(:d_check).with("postgres_restart").and_return("InProgress")
      expect { nx.return_to_recovery }.to nap(2)

      expect(nx.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,1/5,1/5,00000001\n")
      expect_client_ports(nx, :open)
      expect(nx.vm.sshable).to receive(:d_clean).with("configure_postgres")
      expect { nx.return_to_recovery }.to hop("prepare_taking_over")
      expect(nx.returning).to eq("recovered")
    end

    it "opens no ports on a VM without a host, where none were closed" do
      retired.vm.update(vm_host_id: nil)
      nx = nexus("return_to_recovery", returning: "starting")
      expect(nx.vm.sshable).to receive(:d_check).with("configure_postgres").and_return("Succeeded")
      expect(nx.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,1/5,1/5,00000001\n")
      expect(nx.vm.sshable).to receive(:d_clean).with("configure_postgres")
      expect { nx.return_to_recovery }.to hop("prepare_taking_over")
    end

    it "has the others restarted and a backup taken, because they may know a timeline that was given up" do
      nx = nexus("taking_over", returning: "recovered", promote_requested: true)
      sibling.update(physical_slot_ready_id: retired.id)
      expect(nx.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check promote_postgres").and_return("Succeeded")
      expect { nx.taking_over }.to hop("cancel_ongoing_backup")
      expect(sibling.restart_set?(cached: false)).to be true
      expect(sibling.reload.physical_slot_ready_id).to be_nil
      expect(retired.restart_set?(cached: false)).to be false
      expect(postgres_timeline.take_backup_for_converge_set?).to be true
      expect(postgres_server.retired_set?(cached: false)).to be true
      expect(nx.returning).to be_nil
    end
  end

  it "restarts a standby that is catching up on request" do
    standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
    standby.incr_restart
    nx = described_class.new(standby.strand)
    expect(nx.vm.sshable).to receive(:_cmd).with(/systemctl show/, timeout: 15).and_return("active\n")
    expect(nx.postgres_server).to receive(:restart_sensitive_params_safe?).and_return(true)
    expect(nx).to receive(:daemonized_restart).and_return(true)
    expect { nx.wait_catch_up }.to nap(1)
    expect(standby.restart_set?(cached: false)).to be false
  end

  def primary_of(nexus)
    nexus.resource.representative_server.vm.sshable
  end

  it "replaces a standby that does not start again because it has more WAL than the server that was gone back to" do
    standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
    standby.incr_restart
    standby.update_last_known_lsn("0/1")
    postgres_server.update_last_known_lsn("1/0")
    nx = described_class.new(standby.strand)
    expect(primary_of(nx)).to receive(:_cmd).with(/psql/, stdin: /pg_read_file/, timeout: 5).and_return("00000004,\"2\t0/3000000\tx\n\"\n")
    expect(nx.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_replay_lsn/, timeout: 5).and_raise(Sshable::SshError.new("psql", "", "", 2, nil))
    expect(nx.vm.sshable).to receive(:_cmd).with(/systemctl show/, timeout: 15).and_return("failed\n").twice
    expect(nx.vm.sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15).and_return("Minimum recovery ending location:     0/3000001\nMin recovery ending loc's timeline:   3\n")
    expect { nx.wait_catch_up }.to nap(0)
    expect(standby.recycle_unavailable_server_set?(cached: false)).to be true

    nx = described_class.new(Strand[standby.id])
    expect(primary_of(nx)).to receive(:_cmd).with(/psql/, stdin: /"state" = 'streaming'/).and_return("")
    expect(nx.vm.sshable).not_to receive(:_cmd)
    expect { nx.wait_catch_up }.to nap(5)
  end

  describe "#retire_replaced_servers" do
    let(:standby_nx) { described_class.new(create_standby(label: "taking_over").strand) }

    def retire(keep: true)
      described_class.new(standby_nx.strand).retire_replaced_servers(keep:)
      [postgres_server, retired].map { [it.retired_set?(cached: false), it.destroy_set?(cached: false)] }
    end

    it "keeps only the last primary, if it is fenced" do
      retired
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"locked_out" => true}])
      expect(retire).to eq([[false, true], [true, true]])

      postgres_server.decr_destroy
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"locked_out" => true, "lockout_succeeded" => true}])
      expect(retire).to eq([[true, false], [true, true]])
    end

    it "keeps nothing for a new WAL stream" do
      retired
      postgres_server.strand.update(label: "wait_in_fence")
      expect(retire(keep: false)).to eq([[false, true], [true, true]])
    end

    it "keeps no server whose network interface may have been removed, but any that was shut down for a planned failover" do
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"lockout_succeeded" => true}])
      postgres_resource.location.update(provider: "aws")
      expect(PostgresServer[postgres_server.id].can_be_kept?).to be false
      postgres_server.strand.update(label: "wait_in_fence")
      expect(PostgresServer[postgres_server.id].can_be_kept?).to be true
    end
  end
end

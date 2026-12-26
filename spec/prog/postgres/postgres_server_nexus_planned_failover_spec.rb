# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresServerNexus do
  subject(:nx) { described_class.new(postgres_server.strand) }

  let(:project) { Project.create(name: "test-project") }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource, timeline: postgres_timeline) }
  let(:standby) { create_standby }
  let(:sshable) { nx.postgres_server.vm.sshable }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
  end

  def aborted_page
    Page.from_tag_parts("PGPlannedFailoverAborted", postgres_resource.id)
  end

  def standby_nexus(label, **frame)
    standby.strand.update(label:, stack: [{"take_over_mode" => "planned", **frame.transform_keys(&:to_s)}])
    described_class.new(standby.strand)
  end

  def passed_deadline
    {deadline_at: (Time.now - 1).to_s, deadline_target: "backfill_wal_archive"}
  end

  def expect_abort(reason)
    expect(postgres_server.unfence_set?(cached: false)).to be true
    expect(postgres_server.lockout_set?(cached: false)).to be false
    expect(aborted_page.summary).to include(reason)
  end

  describe "waiting for the fence" do
    it "aborts instead of replacing a primary that became unavailable, as that is up to its own strand" do
      postgres_server.strand.update(label: "unavailable")
      standby_nx = standby_nexus("wait_fencing_of_old_primary")
      standby_nx.incr_hold_lockout
      expect { standby_nx.wait_fencing_of_old_primary }.to hop("wait")
      expect_abort("#{postgres_server.ubid} became unavailable")
      expect(standby_nx.take_over_mode).to be_nil
      expect(standby.hold_lockout_set?(cached: false)).to be false
    end

    it "aborts if the primary is not fenced in time" do
      postgres_server.strand.update(label: "fence")
      expect { standby_nexus("wait_fencing_of_old_primary", **passed_deadline).wait_fencing_of_old_primary }.to hop("wait")
      expect_abort("was not fenced in time")
    end
  end

  describe "#verify_planned_take_over" do
    let(:standby_nx) { standby_nexus("verify_planned_take_over") }

    before { postgres_server.strand.update(label: "wait_in_fence") }

    def expect_control_data(result)
      expectation = expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).with("sudo -u postgres /usr/lib/postgresql/18/bin/pg_controldata -D /dat/18/data", timeout: 15)
      result.is_a?(Exception) ? expectation.and_raise(result) : expectation.and_return("Database cluster state:               #{result}\nLatest checkpoint location:           1/5000028\nLatest checkpoint's REDO location:    1/5000000\n")
    end

    def expect_position(lsn)
      expect(standby_nx.postgres_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,#{lsn},#{lsn},00000001\n")
    end

    it "takes over once the standby has the last record of the primary" do
      expect_control_data("shut down")
      expect_position("1/50000A0")
      expect { standby_nx.verify_planned_take_over }.to hop("prepare_taking_over")
      expect(aborted_page).to be_nil
    end

    it "aborts if the standby lacks something, which will not come any more" do
      expect_control_data("shut down")
      expect_position("1/5000028")
      expect { standby_nx.verify_planned_take_over }.to hop("wait")
      expect_abort("received WAL up to 1/5000028, but #{postgres_server.ubid} was shut down at 1/5000028")
    end

    it "aborts if the primary was not shut down cleanly" do
      expect_control_data("in production")
      expect { standby_nx.verify_planned_take_over }.to hop("wait")
      expect_abort("was not shut down cleanly")
    end

    it "asks again for a moment if one of the two cannot be asked" do
      expect_control_data(Errno::ECONNREFUSED.new)
      expect { standby_nx.verify_planned_take_over }.to nap(1)

      expect_control_data("shut down")
      expect_position("")
      expect { standby_nx.verify_planned_take_over }.to nap(1)
      expect(aborted_page).to be_nil

      standby_nx.take_over_blocked_since = Time.now.to_i - 16
      expect_control_data(Errno::ECONNREFUSED.new)
      expect { standby_nx.verify_planned_take_over }.to hop("wait")
      expect_abort("cannot read where #{postgres_server.ubid} was shut down")
    end

    it "waits for another standby that is already taking over" do
      create_standby(label: "taking_over")
      expect_control_data("shut down")
      expect_position("1/50000A0")
      expect { standby_nx.verify_planned_take_over }.to hop("wait")
      expect(postgres_server.unfence_set?(cached: false)).to be false
    end

    it "has nothing to verify after an upgrade, or for a read replica" do
      standby.update(version: "17")
      expect { standby_nx.verify_planned_take_over }.to hop("prepare_taking_over")

      postgres_resource.update(parent_id: create_postgres_resource(project:, location_id:).id)
      standby.update(version: "18")
      expect { described_class.new(standby.strand).verify_planned_take_over }.to hop("prepare_taking_over")
    end
  end

  describe "the primary, when the failover is aborted" do
    before { nx.incr_unfence }

    let(:autostart_cmd) { "echo auto | sudo tee /etc/postgresql/18/main/start.conf > /dev/null && sudo sync /etc/postgresql/18/main/start.conf" }

    it "does not start to fence, and lets clients in again if it was locked before an outage" do
      nx.incr_fence
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_return("")
      expect { nx.wait }.to hop("configure")
      expect([nx.fence_set?, nx.unfence_set?]).to eq([false, false])
    end

    it "lets clients back in if Postgres is still running" do
      expect(sshable).to receive(:_cmd).with("sudo systemctl start postgres-metrics.timer").and_return("")
      expect { nx.fence }.to hop("wait")
      expect(postgres_server.configure_set?(cached: false)).to be true
      expect(postgres_server.unfence_set?(cached: false)).to be false
    end

    it "becomes unavailable if it is lost before it is started again, so that it is replaced" do
      ["wait_in_fence", "wait"].each do |label|
        postgres_server.strand.update(label:)
        lost = described_class.new(postgres_server.strand)
        expect(lost.vm.sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_raise(Errno::ECONNREFUSED)
        expect(lost.vm.sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
        expect { lost.send(label) }.to hop("unavailable")
        expect(postgres_server.unfence_set?(cached: false)).to be true
      end
    end

    it "is tried again if only the command failed" do
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_raise(Sshable::SshError.new("", "", "", 1, nil))
      expect(sshable).to receive(:_cmd).with("true").and_return("")
      expect { nx.wait_in_fence }.to raise_error(Sshable::SshError)
      expect(postgres_server.unfence_set?(cached: false)).to be true
    end

    it "becomes unavailable if it is lost while Postgres is still running" do
      postgres_server.strand.update(label: "fence")
      expect(sshable).to receive(:_cmd).at_least(:once).and_raise(Errno::ECONNREFUSED)
      expect { nx.fence }.to hop("unavailable")
    end

    it "is not brought back later if it is locked out first" do
      expect { nx.lockout }.to hop("wait_lockout_attempt")
      expect(postgres_server.unfence_set?(cached: false)).to be false
    end
  end

  describe "the primary, when it fails while it is being fenced" do
    it "becomes unavailable, so that it is replaced" do
      ["fence", "wait_fence_stop"].each do |label|
        postgres_server.strand.update(label:)
        nx = described_class.new(postgres_server.strand)
        expect(nx.vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED).at_least(:once)
        expect { nx.send(label) }.to hop("unavailable")
        expect(nx.fence_set?).to be true
      end
    end

    it "goes on with the fence if it is still up" do
      nx.strand.label = "wait_fence_stop"
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check stop_postgres").and_raise(Errno::ECONNREFUSED)
      expect(sshable).to receive(:_cmd).with("true").and_return("")
      expect { nx.wait_fence_stop }.to raise_error(Errno::ECONNREFUSED)
    end
  end

  it "resolves the page about an aborted one once a failover succeeds" do
    postgres_resource.page_planned_failover_aborted("test")
    standby_nx = standby_nexus("taking_over", promote_requested: true)
    expect(standby_nx.postgres_server.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check promote_postgres").and_return("Succeeded")
    postgres_server
    expect { standby_nx.taking_over }.to hop("cancel_ongoing_backup")
    expect(aborted_page.resolve_set?).to be true
  end

  describe "the choice of the standby" do
    let(:server) { PostgresServer[postgres_server.id] }

    before do
      postgres_server.strand.update(label: "wait")
      standby.update(physical_slot_ready_id: postgres_server.id)
      standby.vm.update(family: "standard", vcpus: 2)
      server.resource.servers.each { allow(it).to receive(:needs_recycling?).and_return(false) }
    end

    def expect_lag(result)
      expect(server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /\ASELECT pg_wal_lsn_diff\(pg_current_wal_lsn\(\), "flush_lsn"\).*'#{standby.ubid}'.*"state" = 'streaming'/).and_return(result)
    end

    def allow_position
      expect(server.resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,1/5,1/5,00000001\n")
    end

    it "is limited to standbys that stream and are not far behind" do
      expect_lag("\n")
      expect(server.trigger_failover(mode: "planned")).to be false
      expect_lag("90000000\n")
      expect(server.trigger_failover(mode: "planned")).to be false
      expect_lag("80\n")
      allow_position
      expect(server).to receive(:unsynced_logical_failover_slots).and_return([])
      expect(server.trigger_failover(mode: "planned")).to be true
      expect(standby.planned_take_over_set?(cached: false)).to be true
    end

    it "does not ask a primary that is fenced already" do
      postgres_server.strand.update(label: "wait_in_fence")
      allow_position
      expect(server).to receive(:unsynced_logical_failover_slots).and_return([])
      expect(server.failover_target(mode: "planned").id).to eq(standby.id)
    end

    it "waits for a primary that is still coming back" do
      expect(server.ready_for_planned_failover?).to be true
      %w[unfence restart configure].each do |name|
        postgres_server.send(:"incr_#{name}")
        expect(PostgresServer[postgres_server.id].trigger_failover(mode: "planned")).to be false
        postgres_server.send(:"decr_#{name}")
      end
      postgres_server.strand.update(label: "configure")
      expect(PostgresServer[postgres_server.id].ready_for_planned_failover?).to be false
    end
  end
end

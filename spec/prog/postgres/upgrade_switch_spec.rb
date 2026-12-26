# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "Switch to an upgraded Postgres server" do # rubocop:disable RSpec/DescribeClass
  let(:project) { Project.create(name: "test-project") }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource, timeline: postgres_timeline) }
  let(:candidate) { create_standby }
  let(:converge) {
    Strand.create(prog: "Postgres::ConvergePostgresResource", label: "wait_fence_primary", parent_id: postgres_resource.strand.id, stack: [{"subject_id" => postgres_resource.id}])
  }
  let(:units) { Hash.new("NotStarted") }
  let(:aborted_page) { Page.from_tag_parts("PGPlannedFailoverAborted", postgres_resource.id) }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
    Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location_id:, project_id: service_project.id)
    postgres_resource.update(target_version: "18")
    postgres_server.update(version: "17")
    postgres_server.strand.update(label: "wait_in_fence")
    postgres_server.update_last_known_lsn("1/5000000")
    candidate.update(version: "17", physical_slot_ready_id: postgres_server.id)

    vm_host = create_vm_host(location_id:)
    boot_image = BootImage.create(vm_host_id: vm_host.id, name: "ubuntu-jammy", version: PostgresResource::UPGRADE_IMAGE_MIN_VERSIONS.dig("ubuntu-2204", "18"), size_gib: 10)
    candidate.vm.update(vm_host_id: vm_host.id)
    candidate.vm.vm_storage_volumes_dataset.where(boot: true).update(boot_image_id: boot_image.id)

    allow(Sshable).to receive(:call).and_wrap_original do |original, values|
      sshable = original.call(values)
      allow(sshable).to receive(:_cmd) { |cmd, stdin: nil, **| answer(sshable.id, cmd, stdin) }
      sshable
    end
  end

  def answer(id, cmd, stdin)
    case cmd
    when /daemonizer2 (check|run|clean) (\w+)/
      unit = [id, $2]
      case $1
      when "check" then units[unit]
      when "run" then units[unit] = "Succeeded"
      else units.delete(unit)
      end
    when /pg_controldata/
      "Database cluster state:               shut down\nLatest checkpoint location:           1/5000028\n"
    when /psql/
      raise Sshable::SshError.new(cmd, "", "failed: Connection refused\n", 2, nil) if id == postgres_server.vm.sshable.id

      query(stdin)
    else
      ""
    end
  end

  def query(sql)
    promoted = PostgresServer[candidate.id].version == "18"
    case sql
    when /pg_last_wal_receive_lsn\(\), GREATEST/ then promoted ? "f,,,00000001\n" : "t,1/50000A0,1/50000A0,00000001\n"
    when /\ASELECT pg_is_in_recovery\(\)\z/ then promoted ? "f\n" : "t\n"
    else ""
    end
  end

  def run_strands(rounds: 40)
    rounds.times do
      break if yield

      [converge, candidate, postgres_server].each { Strand[it.id].unsynchronized_run }
    end
    expect(yield).to be true
  end

  def switched?
    Strand[converge.id].label == "wait_prune_servers" && Strand[candidate.id].label == "wait"
  end

  def expect_switch
    run_strands { switched? }
    expect(candidate.reload).to have_attributes(is_representative: true, version: "18", timeline_access: "push", synchronization_status: "ready")
    expect(PostgresServer[postgres_server.id]).to be_nil
    expect(aborted_page).to be_nil
  end

  [PostgresResource::HaType::NONE, PostgresResource::HaType::ASYNC, PostgresResource::HaType::SYNC].each do |ha_type|
    it "takes the upgraded server into service with ha_type #{ha_type}, however long the upgrade took" do
      postgres_resource.update(ha_type:)
      postgres_server.lsn_monitor_ds.update(observed_at: Time.now - 30 * 60)
      expect_switch
    end
  end

  it "is not held up by a change of the configuration or the size during the upgrade" do
    run_strands { Strand[converge.id].label == "upgrade_standby" }
    postgres_server.incr_configure
    postgres_server.incr_restart
    postgres_resource.update(target_vm_size: "standard-4")
    run_strands { candidate.reload.is_representative }
    expect(postgres_server.unfence_set?(cached: false)).to be false
  end

  it "goes back to the old primary if the upgrade fails" do
    units[[candidate.vm.sshable.id, "upgrade_postgres"]] = "Failed"
    run_strands { Strand[converge.id].label == "upgrade_failed" && Strand[candidate.id].label == "wait_locked_out" }
    expect(candidate.reload).to have_attributes(is_representative: false, version: "17", synchronization_status: "catching_up")
    expect(postgres_server.reload.is_representative).to be true
    expect(postgres_server.failover_target(mode: "planned")).to be_nil
  end
end

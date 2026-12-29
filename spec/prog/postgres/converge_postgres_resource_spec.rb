# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Postgres::ConvergePostgresResource do
  subject(:nx) { described_class.new(strand) }

  let(:postgres_service_project) { Project.create(name: "postgres-service-project") }
  let(:project) { Project.create(name: "converge-test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:location) { Location[location_id] }
  let(:timeline) { create_postgres_timeline(location_id:) }
  let(:private_subnet) {
    PrivateSubnet.create(
      name: "pg-subnet", project_id: project.id, location_id:,
      net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
    )
  }

  let(:pg) {
    pr = create_postgres_resource(project:, location_id:)
    Firewall.create(name: "#{pr.ubid}-internal-firewall", location_id:, project_id: postgres_service_project.id)
    pr
  }

  let(:strand) {
    Strand.create(
      prog: "Postgres::ConvergePostgresResource", label: "start",
      parent_id: pg.strand.id,
      stack: [{"subject_id" => pg.id}],
    )
  }
  let(:refresh_versions) { Prog::Postgres::ScanResourceCtype::REFRESH_VERSIONS_SQL }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(postgres_service_project.id)
  end

  # The queries that trigger_failover runs to pick the standby.
  def expect_failover_queries
    psql = %(PGOPTIONS='-c statement_timeout=60s' psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1')
    expect(nx.postgres_resource.servers.find { !it.is_representative }.vm.sshable).to receive(:_cmd)
      .with(/statement_timeout\\=3s psql -U postgres/, stdin: "SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), GREATEST(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()), (SELECT max(substr(name, 1, 8)) FROM pg_ls_waldir() WHERE name ~ '^[0-9A-F]{24}$')", timeout: 5).and_return("t,0/1234567,0/1234567,00000001")
    expect_streaming_candidate
    expect(nx.postgres_resource.representative_server.vm.sshable).to receive(:_cmd)
      .with(psql, stdin: "SELECT slot_name, confirmed_flush_lsn, invalidation_reason FROM pg_replication_slots WHERE slot_type = 'logical' AND failover").and_return("")
  end

  def expect_streaming_candidate(lag = "80\n")
    expect(nx.postgres_resource.representative_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_wal_lsn_diff.*"state" = 'streaming'/).and_return(lag)
  end

  def create_server(vm_host_data_center: "default-dc", timeline: self.timeline, resource: pg, is_representative: false, version: nil, image_family: nil, subnet_az: nil, zone_suffix: nil, upgrade_candidate: false)
    server = create_postgres_server(resource:, timeline:, is_representative:)
    server.strand.update(label: "wait")
    server.update(version:) if version
    server.update(image_family:) if image_family
    vm = server.vm

    if vm_host_data_center
      vm_host = create_vm_host(location_id: resource.location_id, data_center: vm_host_data_center)
      vm.update(vm_host_id: vm_host.id)
    end

    if subnet_az
      NicAwsResource.create_with_id(vm.user_nic.id, subnet_az:)
    end

    if zone_suffix
      location_az = LocationAz.first(location_id: resource.location_id, az: zone_suffix) ||
        LocationAz.create(location_id: resource.location_id, az: zone_suffix)
      VmGcpResource.create_with_id(vm, location_az_id: location_az.id)
    end

    if upgrade_candidate
      unless vm.vm_host_id
        vm_host = create_vm_host(location_id: resource.location_id)
        vm.update(vm_host_id: vm_host.id)
      end
      boot_image = BootImage.create(vm_host_id: vm.vm_host_id, name: "ubuntu-jammy", version: PostgresResource::UPGRADE_IMAGE_MIN_VERSIONS.dig(server.image_family, resource.target_version), size_gib: 10)
      vm.vm_storage_volumes_dataset.where(disk_index: 0).update(boot_image_id: boot_image.id)
    end

    server
  end

  describe "#start" do
    it "rejects invalidated slots before provisioning or requesting a backup" do
      primary = create_server(is_representative: true, version: "17")
      standby = create_server(version: "17")
      pg.update(target_version: "18")
      expect(nx.postgres_resource.representative_server).to receive(:invalidated_logical_slots).and_return({"slot1" => "wal_removed", "slot2" => "rows_removed"})

      expect { nx.start }.to hop("upgrade_failed").and not_change(PostgresServer, :count)
      strand.save_changes
      expect(Strand[strand.id].stack.first["upgrade_error"]).to eq("Upgrade blocked by invalidated logical replication slots. Your database remains online at PostgreSQL 17.")
      expect(Strand[strand.id].stack.first["upgrade_error_details"]).to eq([
        {"Slot" => "slot1", "Reason" => "wal_removed"},
        {"Slot" => "slot2", "Reason" => "rows_removed"},
      ])
      expect(Strand[strand.id].stack.first["upgrade_retryable"]).to be true
      expect(timeline.take_backup_for_converge_set?(cached: false)).to be false
      expect(primary.fence_set?(cached: false)).to be false
      expect(standby.destroy_set?(cached: false)).to be false
    end

    it "continues upgrade preparation without querying an unavailable standby" do
      create_server(is_representative: true, version: "17")
      create_server(version: "17").strand.update(label: "unavailable")
      pg.update(target_version: "18")
      expect(nx.postgres_resource.representative_server).to receive(:invalidated_logical_slots).and_return({})
      expect(nx.postgres_resource.servers.find { !it.is_representative }.vm.sshable).not_to receive(:_cmd)

      expect { nx.start }.to nap(60)
      expect(nx.postgres_resource.effective_timeline.take_backup_for_converge_set?(cached: false)).to be true
    end

    it "naps if read replica parent is not ready" do
      parent = create_postgres_resource(project:, location_id:)
      create_server(resource: parent, is_representative: true)
      pg.update(parent_id: parent.id)

      expect { nx.start }.to nap(60)
    end

    it "registers a deadline and hops to provision_servers if read replica parent is ready" do
      parent_timeline = create_postgres_timeline(location_id:).tap { it.update(cached_earliest_backup_at: Time.now, latest_backup_size_in_gib: 10) }
      parent = create_postgres_resource(project:, location_id:)
      create_server(timeline: parent_timeline, is_representative: true, resource: parent)
      pg.update(parent_id: parent.id)

      expect(nx).to receive(:register_deadline).with("wait_for_maintenance_window", 10 * 60, message: "finish provisioning servers")
      expect { nx.start }.to hop("provision_servers")
    end

    context "when the latest backup is too large for the new target" do
      before do
        create_server(timeline:, resource: pg, is_representative: true)
        pg.update(target_storage_size_gib: 64)
        timeline.update(latest_backup_size_in_gib: 1024)
      end

      it "increments take_backup_for_converge, registers a deadline, and naps when the semaphore is not set" do
        expect(nx).to receive(:register_deadline).with("wait_for_maintenance_window", 6 * 60 * 60, message: "finish taking backup for converge")

        expect { nx.start }.to nap(60)
        expect(timeline.take_backup_for_converge_set?(cached: false)).to be(true)
      end

      it "naps without re-incrementing when the semaphore is still set" do
        timeline.incr_take_backup_for_converge

        expect { nx.start }.to nap(60)
        expect(timeline.semaphores_dataset.where(name: "take_backup_for_converge").count).to eq(1)
      end

      it "hops to provision_servers once the recorded backup size fits the target" do
        timeline.update(latest_backup_size_in_gib: 50)
        expect(nx).to receive(:register_deadline).with("wait_for_maintenance_window", 10 * 60, message: "finish provisioning servers")

        expect { nx.start }.to hop("provision_servers")
      end
    end

    context "when more WAL than the backup size was written since the latest backup" do
      before do
        timeline.update(latest_backup_size_in_gib: 1, latest_backup_lsn: "0/0")
        create_server(timeline:, resource: pg, is_representative: true).update_last_known_lsn("0/40000001")
      end

      it "takes a fresh backup before provisioning servers" do
        expect { nx.start }.to nap(60)
        expect(timeline.take_backup_for_converge_set?(cached: false)).to be(true)
        expect(nx.strand.stack[0]["deadline_target"]).to eq("wait_for_maintenance_window")
      end
    end
  end

  describe "#provision_servers" do
    before do
      strand.update(label: "provision_servers")
    end

    it "hops to wait_servers_to_be_ready if there are enough fresh servers" do
      create_server(is_representative: true, vm_host_data_center: "dc1")
      expect { nx.provision_servers }.to hop("wait_servers_to_be_ready")
    end

    it "does not provision a new server if there is a server that is not assigned to a vm_host" do
      server = create_server(is_representative: true, vm_host_data_center: "dc1")
      server.incr_recycle
      server.vm.update(vm_host_id: nil)
      expect { nx.provision_servers }.to nap.and not_change(PostgresServer, :count)
    end

    it "provisions a new server without excluding hosts when Config.allow_unspread_servers is true" do
      server = create_server(is_representative: true, vm_host_data_center: "dc1")
      server.incr_recycle
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).by(1)
    end

    it "provisions a new server but excludes currently used data centers" do
      server = create_server(is_representative: true, vm_host_data_center: "dc1")
      server.incr_recycle
      allow(Config).to receive(:allow_unspread_servers).and_return(false)
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).by(1)
    end

    it "does not exclude AZs of recycling servers for aws" do
      location.update(provider: HostProvider::AWS_PROVIDER_NAME)
      LocationAz.create(location_id: location.id, az: "a", zone_id: "az1")
      LocationAz.create(location_id: location.id, az: "b", zone_id: "az2")
      PgAwsAmi.create(aws_location_name: location.name, pg_version: pg.target_version, arch: "x64", aws_ami_id: "ami-test")
      server1 = create_server(is_representative: true, subnet_az: "a")
      server2 = create_server(subnet_az: "b")
      server1.incr_recycle
      server2.incr_recycle
      pg.incr_use_different_az
      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_availability_zones: [])).and_call_original
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).by(1)
    end

    it "provisions a new server in a used az for aws if use_different_az_set? is false" do
      location.update(provider: HostProvider::AWS_PROVIDER_NAME)
      LocationAz.create(location_id: location.id, az: "a", zone_id: "az1")
      PgAwsAmi.create(aws_location_name: location.name, pg_version: pg.target_version, arch: "x64", aws_ami_id: "ami-test")
      server = create_server(is_representative: true, subnet_az: "a")
      server.incr_recycle
      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(availability_zone: "a")).and_call_original
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).by(1)
    end

    it "provisions a new server with the correct timeline for a regular instance" do
      server = create_server(is_representative: true, vm_host_data_center: "dc1")
      server.incr_recycle
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      expect { nx.provision_servers }.to nap
      expect(PostgresServer.order(:created_at).last.timeline_id).to eq(timeline.id)
    end

    it "provisions a new server with the correct timeline for a read replica" do
      parent_timeline = create_postgres_timeline(location_id:)
      parent = create_postgres_resource(project:, location_id:)
      create_server(timeline: parent_timeline, is_representative: true, resource: parent)
      pg.update(parent_id: parent.id)
      server = create_server(is_representative: true, vm_host_data_center: "dc1")
      server.incr_recycle
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      expect { nx.provision_servers }.to nap
      expect(PostgresServer.order(:created_at, is_representative: false).last.timeline_id).to eq(parent_timeline.id)
    end

    it "provisions a new server on AWS even if a server is not assigned to a vm_host" do
      location.update(provider: HostProvider::AWS_PROVIDER_NAME)
      LocationAz.create(location_id: location.id, az: "a", zone_id: "fsn1-az1")
      PgAwsAmi.create(aws_location_name: location.name, pg_version: pg.target_version, arch: "x64", aws_ami_id: "ami-test")
      server = create_server(is_representative: true, subnet_az: "a")
      server.incr_recycle
      server.vm.update(vm_host_id: nil)
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).by(1)
    end

    it "provisions a new server on GCP even if a server is not assigned to a vm_host" do
      location.update(provider: "gcp")
      LocationCredentialGcp.create_with_id(location,
        project_id: "test-project",
        service_account_email: "test@test.iam.gserviceaccount.com",
        credentials_json: "{}")
      PgGceImage.where(arch: "x64").each(&:destroy)
      PgGceImage.create(arch: "x64", gce_image_name: "postgres-x64-test", pg_versions: ["16", "17", "18"])
      server = create_server(is_representative: true, zone_suffix: "a")
      server.incr_recycle
      server.vm.update(vm_host_id: nil)
      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).from(1).to(2)
    end

    it "fails fast on GCP upgrade when no dual-version image is available" do
      location.update(provider: "gcp")
      LocationCredentialGcp.create_with_id(location,
        project_id: "test-project",
        service_account_email: "test@test.iam.gserviceaccount.com",
        credentials_json: "{}")
      PgGceImage.where(arch: "x64").each(&:destroy)
      PgGceImage.create(arch: "x64", gce_image_name: "pg-17-x64-a", pg_versions: ["17"])
      PgGceImage.create(arch: "x64", gce_image_name: "pg-18-x64-b", pg_versions: ["18"])
      create_server(is_representative: true, version: "17", zone_suffix: "a")
      pg.update(target_version: "18")

      expect {
        nx.provision_servers
      }.to raise_error(
        RuntimeError,
        /No dual-version GCE image found for arch x64 covering pg_version=17 \+ target_version=18/,
      ).and not_change(PostgresServer, :count)
    end

    it "provisions a GCP upgrade standby on the dual-version image when one exists" do
      location.update(provider: "gcp")
      LocationCredentialGcp.create_with_id(location,
        project_id: "test-project",
        service_account_email: "test@test.iam.gserviceaccount.com",
        credentials_json: "{}")
      expect(Config).to receive(:postgres_gce_image_gcp_project_id).and_return("image-hosting-project")
      PgGceImage.where(arch: "x64").each(&:destroy)
      PgGceImage.create(arch: "x64", gce_image_name: "pg-16-17-18-x64", pg_versions: ["16", "17", "18"])
      PgGceImage.create(arch: "x64", gce_image_name: "pg-18-19-x64", pg_versions: ["18", "19"])
      create_server(is_representative: true, version: "17", zone_suffix: "a")
      pg.update(target_version: "18")

      expect { nx.provision_servers }.to nap.and change(PostgresServer, :count).from(1).to(2)
      new_standby = PostgresServer.where(is_representative: false).first
      expect(new_standby.vm.boot_image).to eq(
        "projects/image-hosting-project/global/images/pg-16-17-18-x64",
      )
      expect(new_standby.version).to eq("17")
    end
  end

  describe "#wait_servers_to_be_ready" do
    before do
      strand.update(label: "wait_servers_to_be_ready")
    end

    it "hops to provision_servers if there is not enough fresh servers" do
      server = create_server(is_representative: true)
      server.incr_recycle
      expect { nx.wait_servers_to_be_ready }.to hop("provision_servers")
    end

    it "hops to wait_for_maintenance_window if there are enough ready servers" do
      create_server(is_representative: true)
      expect { nx.wait_servers_to_be_ready }.to hop("wait_for_maintenance_window")
    end

    describe "with a server that is being built" do
      let(:standby) { create_server.tap { it.strand.update(label: "wait_bootstrap_rhizome") } }
      let(:sshable) { nx.postgres_resource.servers.find { it.id == standby.id }.vm.sshable }

      before do
        pg.update(ha_type: "async")
        create_server(is_representative: true)
        standby.vm.update(provisioned_at: Time.now)
        standby.incr_initial_provisioning
      end

      it "remembers since when its VM does not answer" do
        expect(sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
        expect(sshable).to receive(:_cmd).with(/df/).and_raise(Errno::ECONNREFUSED)
        expect { nx.wait_servers_to_be_ready }.to nap(60)
        expect(nx.unreachable_since).to match(standby.id => be_within(5).of(Time.now.to_i))
        expect(standby.recycle_unavailable_server_set?).to be false
      end

      it "has it replaced if its VM has not answered for 5 minutes" do
        refresh_frame(nx, new_values: {"unreachable_since" => {standby.id => Time.now.to_i - 301}})
        expect(sshable).to receive(:_cmd).with("true").and_raise(Sshable::SshTimeout.new("true", "", "", nil, nil))
        expect { nx.wait_servers_to_be_ready }.to nap(0)
        expect(standby.recycle_unavailable_server_set?).to be true
        expect { described_class.new(nx.strand.reload).wait_servers_to_be_ready }.to hop("provision_servers")
      end

      it "has the server that a version upgrade waits for replaced too" do
        pg.update(target_version: "17")
        PostgresServer.dataset.update(version: "16")
        candidate = create_server(version: "16", upgrade_candidate: true)
        candidate.vm.update(provisioned_at: Time.now)
        candidate.incr_initial_provisioning
        candidate.strand.update(label: "wait_bootstrap_rhizome")
        standby.incr_recycle_unavailable_server
        expect(nx.postgres_resource.upgrade_candidate_server.id).to eq(candidate.id)
        refresh_frame(nx, new_values: {"unreachable_since" => {candidate.id => Time.now.to_i - 301}})
        expect(nx.postgres_resource.servers.find { it.id == candidate.id }.vm.sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
        expect { nx.wait_servers_to_be_ready }.to nap(0)
        expect(candidate.recycle_unavailable_server_set?).to be true
        expect(PostgresResource[pg.id].has_enough_fresh_servers?).to be false
      end

      it "leaves a server alone that is not being built, such as a retired one whose VM is stopped" do
        standby.decr_initial_provisioning
        standby.incr_retired
        standby.strand.update(label: "wait_locked_out")
        refresh_frame(nx, new_values: {"unreachable_since" => {standby.id => Time.now.to_i - 301}})
        expect(nx.replace_lost_servers).to be false
        expect(nx.unreachable_since).to be_empty
      end

      it "starts over if the VM answers in between" do
        refresh_frame(nx, new_values: {"unreachable_since" => {standby.id => Time.now.to_i - 299}})
        expect(sshable).to receive(:_cmd).with("true").and_return("")
        expect(sshable).to receive(:_cmd).with(/df/).and_return("0\n")
        expect { nx.wait_servers_to_be_ready }.to nap(60)
        expect(nx.unreachable_since).to be_empty
        expect(standby.recycle_unavailable_server_set?).to be false
      end

      it "does not count the time before its VM is created" do
        standby.vm.update(provisioned_at: nil)
        expect(sshable).to receive(:_cmd).with(/df/).and_raise(Errno::ECONNREFUSED)
        expect { nx.wait_servers_to_be_ready }.to nap(60)
        expect(nx.unreachable_since).to be_empty
      end
    end

    it "waits and extends deadline if disk usage increased" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      standby = create_server
      standby.strand.update(label: "wait_catch_up")
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc).to receive(:data_disk_usage).and_return(1024000)
      standby.update_last_known_lsn("0/0")
      expect { nx.wait_servers_to_be_ready }.to nap
      expect(strand.stack.first["total_disk_usage"]).to eq(1024000)
    end

    it "waits and extends deadline if lsn advanced" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      standby = create_server
      standby.strand.update(label: "wait_catch_up")
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc).to receive(:data_disk_usage).and_return(1024000)
      standby.update_last_known_lsn("0/1234567")
      refresh_frame(nx, new_values: {"total_disk_usage" => 2048000})
      expect { nx.wait_servers_to_be_ready }.to nap
      expect(strand.stack.first["total_lsn"]).to eq(standby.lsn2int("0/1234567"))
      expect(strand.stack.first["total_disk_usage"]).to eq(2048000)
    end

    it "waits without extending deadline if neither disk usage nor lsn increased" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      standby = create_server
      standby.strand.update(label: "wait_catch_up")
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc).to receive(:data_disk_usage).and_return(1024000)
      standby.update_last_known_lsn("0/1234567")
      refresh_frame(nx, new_values: {"total_disk_usage" => 2048000, "total_lsn" => standby.lsn2int("0/FFFFFFF")})
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_servers_to_be_ready }.to nap
    end

    it "treats last_known_lsn as zero when it is nil" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      standby = create_server
      standby.strand.update(label: "wait_catch_up")
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc).to receive(:data_disk_usage).and_return(0)
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_servers_to_be_ready }.to nap
    end

    it "sums disk usage and lsn across multiple standbys" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      standby1 = create_server
      standby1.strand.update(label: "wait_catch_up")
      standby2 = create_server
      standby2.strand.update(label: "wait_catch_up")

      standby1.update_last_known_lsn("0/100")
      standby2.update_last_known_lsn("0/200")

      servers = nx.postgres_resource.servers
      expect(servers.reject { it.is_representative }).to all(receive(:data_disk_usage).and_return(512000))

      expect { nx.wait_servers_to_be_ready }.to nap
      expect(strand.stack.first["total_disk_usage"]).to eq(1024000)
      expect(strand.stack.first["total_lsn"]).to eq(standby1.lsn2int("0/100") + standby2.lsn2int("0/200"))
    end

    it "ignores recycling standbys when checking progress" do
      pg.update(ha_type: "async")
      create_server(is_representative: true)
      recycling_standby = create_server
      recycling_standby.incr_recycle
      fresh_standby = create_server
      fresh_standby.strand.update(label: "wait_catch_up")
      servers = nx.postgres_resource.servers
      recycling_from_assoc = servers.find { it.id == recycling_standby.id }
      fresh_from_assoc = servers.find { it.id == fresh_standby.id }
      expect(recycling_from_assoc).not_to receive(:data_disk_usage)
      recycling_standby.update_last_known_lsn("0/FFFFFFF")
      expect(fresh_from_assoc).to receive(:data_disk_usage).and_return(1024000)
      fresh_standby.update_last_known_lsn("0/0")
      expect { nx.wait_servers_to_be_ready }.to nap
      expect(strand.stack.first["total_disk_usage"]).to eq(1024000)
    end
  end

  describe "#recycle_representative_server" do
    before do
      strand.update(label: "recycle_representative_server")
    end

    it "naps if there is an ongoing failover" do
      server = create_server(is_representative: true)
      server.incr_recycle
      server.incr_planned_take_over
      expect { nx.recycle_representative_server }.to nap(60)
    end

    it "hops to prune_servers if the representative server does not need recycling" do
      create_server(is_representative: true)
      expect { nx.recycle_representative_server }.to hop("prune_servers")
    end

    it "hops to provision_servers if there are not enough ready servers" do
      server = create_server(is_representative: true)
      server.incr_recycle
      expect { nx.recycle_representative_server }.to hop("provision_servers")
    end

    describe "after an upgrade" do
      let(:candidate) { create_server(version: pg.target_version, upgrade_candidate: true) }

      before do
        create_server(is_representative: true, version: "16").strand.update(label: "wait_in_fence")
        candidate.strand.update(label: "configure")
      end

      it "waits for the upgraded server instead of going back, and pages if that takes long" do
        expect { nx.recycle_representative_server }.to nap(5)
        expect(strand.stack.first["deadline_target"]).to eq("prune_servers")
      end

      it "switches once the upgraded server is ready" do
        candidate.strand.update(label: "wait")
        expect(nx.postgres_resource.representative_server).to receive(:trigger_failover).with(mode: "planned", switch_timeline: false, lockout: false)
        expect { nx.recycle_representative_server }.to nap(60)
      end

      it "goes back if the server was not upgraded, or is gone" do
        candidate.update(version: "16")
        expect { nx.recycle_representative_server }.to hop("provision_servers")

        fresh = described_class.new(Strand[strand.id])
        expect(fresh.postgres_resource).to receive(:upgrade_candidate_server).at_least(:once).and_return(nil)
        expect { fresh.recycle_representative_server }.to hop("provision_servers")
      end
    end

    it "hops to prune_servers if storage auto-scale was canceled" do
      server = create_server(is_representative: true)
      server.incr_recycle
      create_server(is_representative: false)
      pg.incr_storage_auto_scale_canceled
      expect { nx.recycle_representative_server }.to hop("prune_servers")
    end

    it "naps if advisory lock cannot be acquired before failover" do
      server = create_server(is_representative: true)
      server.incr_recycle
      create_server(is_representative: false)
      expect(DB).to receive(:get).with(Sequel.function(:pg_try_advisory_xact_lock, pg.storage_auto_scale_lock_key)).and_return(false)
      expect { nx.recycle_representative_server }.to nap(5)
    end

    it "does not increment storage_auto_scale_not_cancellable redundantly" do
      server = create_server(is_representative: true)
      server.incr_recycle
      create_server(is_representative: false)
      expect { nx.recycle_representative_server }.to nap(60)
      nx.postgres_resource.reload # break semaphores cache
      expect { nx.recycle_representative_server }.to nap(60)
      expect(nx.postgres_resource.reload.semaphores.count { it.name == "storage_auto_scale_not_cancellable" }).to eq(1)
    end

    it "triggers failover when representative needs recycling and standby is ready" do
      server = create_server(is_representative: true)
      server.incr_recycle
      standby = create_server(is_representative: false)
      standby.update(physical_slot_ready_id: server.id)
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc.vm.sshable).to receive(:_cmd).and_return("t,0/1234567,0/1234567,00000001")
      representative = nx.postgres_resource.representative_server
      expect_streaming_candidate
      expect(representative.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /slot_type = 'logical'/).and_return("")
      expect { nx.recycle_representative_server }.to nap(60)
      expect(standby.planned_take_over_set?(cached: false)).to be true
      expect(standby.hold_lockout_set?(cached: false)).to be false
      expect(strand.stack.first["deadline_target"]).to eq("prune_servers")
    end

    it "holds the new primary in lockout, and targets the failover deadline at start_reindex, if there are jobs to rebuild" do
      server = create_server(is_representative: true)
      server.incr_recycle
      standby = create_server(is_representative: false)
      standby.update(physical_slot_ready_id: server.id)
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i", refresh_versions]}})
      expect_failover_queries
      expect { nx.recycle_representative_server }.to nap(5)
      expect(standby.hold_lockout_set?(cached: false)).to be true
      expect(strand.stack.first["deadline_target"]).to eq("start_reindex")
    end

    it "does not hold the new primary in lockout if the jobs only refresh versions" do
      server = create_server(is_representative: true)
      server.incr_recycle
      standby = create_server(is_representative: false)
      standby.update(physical_slot_ready_id: server.id)
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => [refresh_versions], "postgres" => [refresh_versions]}})
      expect_failover_queries
      expect { nx.recycle_representative_server }.to nap(60)
      expect(standby.planned_take_over_set?(cached: false)).to be true
      expect(standby.hold_lockout_set?(cached: false)).to be false
      expect(strand.stack.first["deadline_target"]).to eq("start_reindex")
    end

    it "hops to start_reindex once the failover is done if there are reindex jobs" do
      create_server(is_representative: true)
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => [refresh_versions]}})
      expect { nx.recycle_representative_server }.to hop("start_reindex")
    end

    it "requests a timeline switch on promote during a family migration" do
      server = create_server(is_representative: true)
      pg.update(target_image_family: "ubuntu-2604")
      standby = create_server(is_representative: false)
      standby.update(physical_slot_ready_id: server.id, image_family: "ubuntu-2604")
      standby_from_assoc = nx.postgres_resource.servers.find { !it.is_representative }
      expect(standby_from_assoc.vm.sshable).to receive(:_cmd).and_return("t,0/1234567,0/1234567,00000001")
      representative = nx.postgres_resource.representative_server
      expect_streaming_candidate
      expect(representative.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /slot_type = 'logical'/).and_return("")
      expect { nx.recycle_representative_server }.to nap(60)
      expect(standby.switch_timeline_on_promote_set?(cached: false)).to be true
    end
  end

  describe "#wait_for_maintenance_window" do
    before do
      strand.update(label: "wait_for_maintenance_window")
      pg.update(maintenance_window_start_at: nil)
    end

    it "hops to provision_servers if there are not enough fresh servers" do
      server = create_server(is_representative: true)
      server.incr_recycle
      expect { nx.wait_for_maintenance_window }.to hop("provision_servers")
    end

    it "hops to recycle_representative_server if in maintenance window and not upgrading" do
      create_server(is_representative: true)
      expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
    end

    context "when the image family changes" do
      before do
        create_server(is_representative: true)
        pg.update(target_image_family: "ubuntu-2604")
        create_server.update(image_family: "ubuntu-2604")
      end

      it "hops to wait_reindex_decision with a deadline until the reindex is decided" do
        expect { nx.wait_for_maintenance_window }.to hop("wait_reindex_decision")
        expect(strand.stack.first["deadline_target"]).to eq("wait_for_maintenance_window")
        expect(Time.new(strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 24 * 60 * 60)
      end

      it "hops to wait_reindex_decision even if the jobs were set early, to prepare the candidate" do
        refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i"]}})
        expect { nx.wait_for_maintenance_window }.to hop("wait_reindex_decision")
      end

      it "hops to recycle_representative_server once the reindex is ready" do
        refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i"]}, "reindex_ready" => true})
        expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
      end
    end

    it "waits for a reindex decision before upgrading onto another image family" do
      server = create_server(is_representative: true, version: "16")
      create_server(version: "16", image_family: "ubuntu-2604", upgrade_candidate: true)
      pg.update(target_image_family: "ubuntu-2604")
      expect { nx.wait_for_maintenance_window }.to hop("wait_reindex_decision")
      expect(server.fence_set?(cached: false)).to be false
    end

    it "fences primary and hops to wait_fence_primary if in maintenance window and upgrading" do
      server = create_server(is_representative: true, version: "16")
      candidate = create_server(version: "16", upgrade_candidate: true)
      expect(nx.postgres_resource.representative_server).to receive(:unsynced_logical_failover_slots).with(candidate).and_return([])
      expect_streaming_candidate
      expect { nx.wait_for_maintenance_window }.to hop("wait_fence_primary")
      expect(server.fence_set?(cached: false)).to be true
      expect(nx.deadline_target).to eq("upgrade_standby")
    end

    it "naps without fencing when the primary is still busy, or does not stream to the upgrade candidate" do
      server = create_server(is_representative: true, version: "16")
      candidate = create_server(version: "16", upgrade_candidate: true)
      server.incr_configure
      expect { nx.wait_for_maintenance_window }.to nap(30)

      server.decr_configure
      nx.postgres_resource.reload
      expect(nx.postgres_resource.representative_server).to receive(:unsynced_logical_failover_slots).with(candidate).and_return([])
      expect_streaming_candidate("\n")
      expect { nx.wait_for_maintenance_window }.to nap(30)
      expect(server.fence_set?(cached: false)).to be false
    end

    it "naps without fencing while the upgrade candidate has a configure or a restart to do" do
      server = create_server(is_representative: true, version: "16")
      candidate = create_server(version: "16", upgrade_candidate: true)
      candidate.strand.update(label: "configure")
      expect { nx.wait_for_maintenance_window }.to nap(5)

      candidate.strand.update(label: "wait")
      candidate.incr_restart
      expect { described_class.new(Strand[strand.id]).wait_for_maintenance_window }.to nap(5)
      expect(server.fence_set?(cached: false)).to be false
    end

    it "naps without fencing when upgrade candidate has unsynced logical failover slots" do
      server = create_server(is_representative: true, version: "16")
      candidate = create_server(version: "16", upgrade_candidate: true)
      expect(nx.postgres_resource.representative_server).to receive(:unsynced_logical_failover_slots).with(candidate).and_return(["slot1"])
      expect(Clog).to receive(:emit).with("Upgrade waiting for logical slot sync", hash_including(missing_slots: ["slot1"]))
      expect { nx.wait_for_maintenance_window }.to nap(30)
      expect(server.fence_set?(cached: false)).to be false
    end

    %w[aws gcp hetzner].each do |provider|
      context "with invalidated logical slots on #{provider}" do
        let(:primary) { create_server(is_representative: true, version: "17") }
        let(:candidate) { create_server(version: "17", upgrade_candidate: true) }

        before do
          pg.update(target_version: "18")
          primary
          candidate
          location.update(provider:)
          # Candidate selection is provider-specific; the preflight is shared.
          allow(nx.postgres_resource).to receive(:upgrade_candidate_server).and_return(candidate)
        end

        it "fails before fencing when a primary slot became invalid after the upgrade request" do
          representative = nx.postgres_resource.representative_server
          expect(representative).to receive(:unsynced_logical_failover_slots).with(candidate).and_return([])
          expect(representative).to receive(:invalidated_logical_slots).and_return({"slot1" => "wal_removed"})
          expect(candidate).to receive(:invalidated_logical_slots).and_return({})

          expect { nx.wait_for_maintenance_window }.to hop("upgrade_failed")
          expect(primary.fence_set?(cached: false)).to be false
          expect(primary.unfence_set?(cached: false)).to be false
        end

        it "fails before fencing when only the standby retains an invalidated slot" do
          representative = nx.postgres_resource.representative_server
          expect(representative).to receive(:unsynced_logical_failover_slots).with(candidate).and_return(["slot1"])
          expect(representative).to receive(:invalidated_logical_slots).and_return({})
          expect(candidate).to receive(:invalidated_logical_slots).and_return({"slot1" => "rows_removed"})

          expect { nx.wait_for_maintenance_window }.to hop("upgrade_failed")
          expect(primary.fence_set?(cached: false)).to be false
        end

        it "fences the primary when neither server has invalidated slots" do
          representative = nx.postgres_resource.representative_server
          expect(representative).to receive(:unsynced_logical_failover_slots).with(candidate).and_return([])
          expect(representative).to receive(:invalidated_logical_slots).and_return({})
          expect(candidate).to receive(:invalidated_logical_slots).and_return({})
          expect_streaming_candidate

          expect { nx.wait_for_maintenance_window }.to hop("wait_fence_primary")
          expect(primary.fence_set?(cached: false)).to be true
        end
      end
    end

    it "hops to recycle_representative_server if in maintenance window and upgrading for read replicas" do
      parent = create_postgres_resource(project:, location_id:)
      pg.update(parent_id: parent.id)
      create_server(is_representative: true, version: "16")
      create_server(version: "16", upgrade_candidate: true)

      expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
    end

    it "waits if not in maintenance window and disk under 95%" do
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      expect(nx.postgres_resource.representative_server).to receive(:disk_usage_percent).and_return(94)
      expect { nx.wait_for_maintenance_window }.to nap(10 * 60)
    end

    it "bypasses maintenance window when disk at or above 95%" do
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      expect(nx.postgres_resource.representative_server).to receive(:disk_usage_percent).and_return(95)
      expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
    end

    it "naps shorter if disk check ssh fails" do
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      expect(nx.postgres_resource.representative_server).to receive(:disk_usage_percent).and_raise(Sshable::SshError.new("df", "", "", 1, nil))
      expect { nx.wait_for_maintenance_window }.to nap(60)
    end

    it "bypasses maintenance window when an aws maintenance event is imminent" do
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      pg.incr_bypass_maintenance_window
      expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
    end

    it "skips the window when scoped to platform-only and no platform maintenance is pending" do
      pg.project.set_ff_postgres_maintenance_window_platform_only(true)
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      expect(nx.postgres_resource).to receive(:pending_platform_maintenance?).and_return(false)
      expect(nx.postgres_resource.representative_server).not_to receive(:disk_usage_percent)
      expect { nx.wait_for_maintenance_window }.to hop("recycle_representative_server")
    end

    it "still applies the window when scoped to platform-only and platform maintenance is pending" do
      pg.project.set_ff_postgres_maintenance_window_platform_only(true)
      pg.update(maintenance_window_start_at: (Time.now.utc.hour + 12) % 24)
      create_server(is_representative: true)
      expect(nx.postgres_resource).to receive(:pending_platform_maintenance?).and_return(true)
      expect(nx.postgres_resource.representative_server).to receive(:disk_usage_percent).and_return(94)
      expect { nx.wait_for_maintenance_window }.to nap(10 * 60)
    end
  end

  describe "#wait_fence_primary" do
    before do
      strand.update(label: "wait_fence_primary")
    end

    describe "when the primary is fenced" do
      let(:primary) { create_server(is_representative: true, version: "16") }
      let(:aborted_page) { Page.from_tag_parts("PGPlannedFailoverAborted", pg.id) }

      before do
        primary.strand.update(label: "wait_in_fence")
        create_server(version: "16", upgrade_candidate: true)
      end

      def expect_position(lsn)
        expect(nx.postgres_resource.representative_server.vm.sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15)
          .and_return("Database cluster state:               shut down\nLatest checkpoint location:           1/5000028\n")
        expect(nx.upgrade_candidate.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,#{lsn},#{lsn},00000001\n")
      end

      it "hops to upgrade_standby if the candidate has all WAL" do
        expect_position("1/50000A0")
        expect { nx.wait_fence_primary }.to hop("upgrade_standby")
      end

      it "lets the candidate finish first if it is being configured, and gives up at the deadline" do
        nx.upgrade_candidate.strand.update(label: "configure")
        expect_position("1/50000A0")
        expect { nx.wait_fence_primary }.to nap(5)
        refresh_frame(nx, new_values: {"deadline_at" => (Time.now - 1).to_s, "deadline_target" => "upgrade_standby"})
        expect_position("1/50000A0")
        expect { nx.wait_fence_primary }.to hop("wait_for_maintenance_window")
        expect(primary.unfence_set?(cached: false)).to be true
        expect(aborted_page.summary).to include("#{nx.upgrade_candidate.ubid} was busy")
      end

      it "brings the primary back if the candidate lacks some" do
        expect_position("1/5000000")
        expect { nx.wait_fence_primary }.to hop("wait_for_maintenance_window")
        expect(primary.unfence_set?(cached: false)).to be true
        expect(aborted_page.summary).to include("received WAL up to 1/5000000")
      end

      it "asks again until the deadline if that is not known" do
        expect_position("")
        expect { nx.wait_fence_primary }.to nap(5)
        refresh_frame(nx, new_values: {"deadline_at" => (Time.now - 1).to_s, "deadline_target" => "upgrade_standby"})
        expect_position("")
        expect { nx.wait_fence_primary }.to hop("wait_for_maintenance_window")
        expect(aborted_page.summary).to include("cannot read the position of")
      end
    end

    it "brings the primary back if it is not fenced in time" do
      server = create_server(is_representative: true, version: "16")
      create_server(version: "16", upgrade_candidate: true)
      server.strand.update(label: "wait_fence_stop")
      refresh_frame(nx, new_values: {"deadline_at" => (Time.now - 1).to_s, "deadline_target" => "upgrade_standby"})
      expect { nx.wait_fence_primary }.to hop("wait_for_maintenance_window")
      expect(server.unfence_set?(cached: false)).to be true
    end

    it "waits when primary is not yet fenced" do
      server = create_server(is_representative: true)
      server.incr_fence
      expect { nx.wait_fence_primary }.to nap(5)

      server.decr_fence
      ["wait_fence_stop", "unavailable", "wait_lockout_attempt"].each do |label|
        server.strand.update(label:)
        nx.postgres_resource.refresh
        expect { nx.wait_fence_primary }.to nap(5)
      end
    end

    it "starts over when the primary was replaced before it was fenced" do
      create_server(is_representative: true)
      expect { nx.wait_fence_primary }.to hop("wait_for_maintenance_window")
    end
  end

  describe "#upgrade_standby" do
    let(:candidate) { create_server(version: "16", upgrade_candidate: true) }

    before do
      strand.update(label: "upgrade_standby")
      nx.instance_variable_set(:@upgrade_candidate, candidate)
    end

    it "hops to update_metadata when upgrade succeeds" do
      expect(candidate.vm.sshable).to receive(:d_check).with("upgrade_postgres").and_return("Succeeded")
      expect(candidate.vm.sshable).to receive(:d_clean).with("upgrade_postgres")
      expect { nx.upgrade_standby }.to hop("update_metadata")
    end

    it "hops to upgrade_failed when upgrade fails" do
      expect(candidate.vm.sshable).to receive(:d_check).with("upgrade_postgres").and_return("Failed")
      expect { nx.upgrade_standby }.to hop("upgrade_failed")
      expect(strand.stack.first).to include("upgrade_error" => "Database upgrade failed. We have reverted the database to the previous version, and it is now available again.", "upgrade_error_details" => [], "upgrade_retryable" => false)
    end

    it "starts upgrade when not started" do
      expect(candidate.vm.sshable).to receive(:d_check).with("upgrade_postgres").and_return("NotStarted")
      expect(candidate).to receive(:configure_hash).and_return({"user_config" => {"wal_level" => "logical"}})
      expect(candidate.vm.sshable).to receive(:d_run).with("upgrade_postgres", "sudo", "postgres/bin/upgrade", pg.target_version, stdin: JSON.generate({"user_config" => {"wal_level" => "logical"}}))
      expect { nx.upgrade_standby }.to nap(5)
    end

    it "cancels the timeline's in-flight backup before starting pg_upgrade" do
      candidate.timeline.update(backup_inprogress_server_id: create_server.id, backup_from_standby: true)
      expect(candidate.vm.sshable).to receive(:d_check).with("upgrade_postgres").and_return("NotStarted")
      expect(candidate.timeline.backup_inprogress_server.vm.sshable).to receive(:_cmd)
        .with("sudo postgres/bin/cancel-ongoing-backup").and_return("").ordered
      expect(candidate).to receive(:configure_hash).and_return({})
      expect(candidate.vm.sshable).to receive(:d_run).with("upgrade_postgres", "sudo", "postgres/bin/upgrade", pg.target_version, stdin: "{}").ordered

      expect { nx.upgrade_standby }.to nap(5)
      expect(timeline.reload.backup_inprogress_server_id).to be_nil
    end

    it "naps if status of the upgrade is unknown" do
      expect(candidate.vm.sshable).to receive(:d_check).with("upgrade_postgres").and_return("Unknown")
      expect { nx.upgrade_standby }.to nap(5)
    end
  end

  describe "#update_metadata" do
    let(:candidate) { create_server(version: "16", upgrade_candidate: true) }

    before do
      strand.update(label: "update_metadata")
      nx.instance_variable_set(:@upgrade_candidate, candidate)
    end

    it "switches to new timeline with credentials and hops to wait_upgrade_candidate" do
      expect(candidate).to receive(:switch_to_new_timeline).with(parent_id: nil)
      expect { nx.update_metadata }.to hop("wait_upgrade_candidate")
      expect(candidate.reload).to have_attributes(
        version: pg.target_version,
        configure_set?: true,
        restart_set?: true,
      )
    end
  end

  describe "#wait_reindex_decision" do
    let(:candidate) { create_server.update(image_family: "ubuntu-2604") }

    before do
      strand.update(label: "wait_reindex_decision")
      create_server(is_representative: true)
      pg.update(target_image_family: "ubuntu-2604")
      candidate
    end

    it "naps until the reindex is decided" do
      expect { nx.wait_reindex_decision }.to nap(60)
    end

    it "installs the rhizome on the candidate, which will hold the lockout, once reindex jobs are set" do
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i", refresh_versions]}})
      expect { nx.wait_reindex_decision }.to hop("wait_reindex_candidate")
      expect(candidate.install_rhizome_set?(cached: false)).to be true
    end

    it "does not install the rhizome if the jobs only refresh versions" do
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => [refresh_versions]}})
      expect { nx.wait_reindex_decision }.to hop("wait_reindex_candidate")
      expect(candidate.install_rhizome_set?(cached: false)).to be false
    end

    context "when upgrading" do
      let(:candidate) { create_server(version: "16", image_family: "ubuntu-2604", upgrade_candidate: true) }

      it "installs the rhizome on the upgrade candidate" do
        pg.representative_server.update(version: "16")
        refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i"]}})
        expect { nx.wait_reindex_decision }.to hop("wait_reindex_candidate")
        expect(candidate.install_rhizome_set?(cached: false)).to be true
      end
    end

    it "hops to wait_for_maintenance_window if the family candidate is gone" do
      candidate.update(image_family: "ubuntu-2204")
      expect { nx.wait_reindex_decision }.to hop("wait_for_maintenance_window")
    end
  end

  describe "#wait_reindex_candidate" do
    let(:candidate) { create_server(image_family: "ubuntu-2604") }

    before do
      strand.update(label: "wait_reindex_candidate")
      create_server(is_representative: true)
      pg.update(target_image_family: "ubuntu-2604")
      candidate
    end

    it "naps until the candidate picks up the rhizome install" do
      candidate.incr_install_rhizome
      expect { nx.wait_reindex_candidate }.to nap(5)
      expect(strand.stack.first["reindex_ready"]).to be_nil
    end

    it "naps while the candidate installs the rhizome" do
      candidate.strand.update(label: "install_rhizome")
      expect { nx.wait_reindex_candidate }.to nap(5)
    end

    it "marks the reindex ready and hops to wait_for_maintenance_window once the candidate is back in wait" do
      expect { nx.wait_reindex_candidate }.to hop("wait_for_maintenance_window")
      expect(strand.stack.first["reindex_ready"]).to be true
    end

    it "hops to wait_for_maintenance_window if the candidate is gone" do
      candidate.update(image_family: "ubuntu-2204")
      expect { nx.wait_reindex_candidate }.to hop("wait_for_maintenance_window")
      expect(strand.stack.first["reindex_ready"]).to be_nil
    end
  end

  describe "#wait_upgrade_candidate" do
    before do
      strand.update(label: "wait_upgrade_candidate")
    end

    it "hops to recycle_representative_server when candidate is ready" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      candidate.strand.update(label: "wait")
      expect { nx.wait_upgrade_candidate }.to hop("recycle_representative_server")
    end

    it "waits when candidate is waiting for restart" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      candidate.incr_restart
      expect { nx.wait_upgrade_candidate }.to nap(5)
    end

    it "waits when candidate is not ready" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      candidate.strand.update(label: "configure")
      expect { nx.wait_upgrade_candidate }.to nap(5)
    end
  end

  describe "#fail_upgrade" do
    it "saves labelled details and whether the failure can be retried" do
      details = [{"Setting" => "max_connections", "Expected" => "at least 100"}]

      expect { nx.fail_upgrade("Upgrade validation failed.", details:, retryable: true) }.to hop("upgrade_failed")
      strand.save_changes
      expect(strand.reload.stack.first.to_h).to include("upgrade_error" => "Upgrade validation failed.", "upgrade_error_details" => details, "upgrade_retryable" => true)
    end

    it "raises a page with the failure details" do
      message = "Upgrade validation failed."
      details = [{"Setting" => "max_connections", "Expected" => "at least 100"}]

      expect { nx.fail_upgrade(message, details:) }.to hop("upgrade_failed").and change(Page, :count).by(1)
      page = Page.from_tag_parts("PostgresUpgradeFailed", pg.id)
      expect(page.resource_id).to eq(pg.id)
      expect(page.details.to_h).to include("upgrade_error" => message, "upgrade_error_details" => details)
    end
  end

  describe "#upgrade_failed" do
    let(:primary) { create_server(is_representative: true, version: "16") }

    before do
      strand.update(label: "upgrade_failed")
      primary.strand.update(label: "wait_in_fence")
    end

    it "consumes a retry request and clears the previous failure and deadline" do
      primary.strand.update(label: "wait")
      strand.update(stack: [{"subject_id" => pg.id, "upgrade_retryable" => true, "upgrade_error" => "old failure", "upgrade_error_details" => [{"Setting" => "old"}], "deadline_target" => "wait_for_maintenance_window", "deadline_at" => Time.now.iso8601, "deadline_notified" => true}])
      Semaphore.incr(strand.id, :retry_upgrade)

      expect { nx.upgrade_failed }.to hop("start")
      expect(strand.stack.first).not_to include("upgrade_error", "upgrade_error_details", "upgrade_retryable", "deadline_at", "deadline_notified")
      expect(strand.semaphores_dataset.where(name: "retry_upgrade")).to be_empty
      expect(primary.fence_set?(cached: false)).to be false
    end

    it "keeps a retry queued until the primary is ready" do
      strand.update(stack: [{"subject_id" => pg.id, "upgrade_retryable" => true}])
      Semaphore.incr(strand.id, :retry_upgrade)

      expect { nx.upgrade_failed }.to nap(5)
      expect(strand.semaphores_dataset.where(name: "retry_upgrade")).not_to be_empty
    end

    it "resolves the upgrade failure page when a retry starts" do
      primary.strand.update(label: "wait")
      strand.update(stack: [{"subject_id" => pg.id, "upgrade_retryable" => true}])
      Prog::PageNexus.assemble("#{pg.ubid} upgrade failed", ["PostgresUpgradeFailed", pg.id], pg.ubid, resource_id: pg.id)
      page = Page.from_tag_parts("PostgresUpgradeFailed", pg.id)
      Semaphore.incr(strand.id, :retry_upgrade)

      expect { nx.upgrade_failed }.to hop("start")
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "ignores retry signals for failures that are not marked retryable" do
      primary.strand.update(label: "wait")
      Semaphore.incr(strand.id, :retry_upgrade)

      expect { nx.upgrade_failed }.to nap(6 * 60 * 60)
      expect(strand.semaphores_dataset.where(name: "retry_upgrade")).to be_empty
    end

    it "logs failure and keeps candidate server without raising a page" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      nx.instance_variable_set(:@upgrade_candidate, candidate)
      expect(candidate.vm.sshable).to receive(:_cmd).with("sudo journalctl -u upgrade_postgres").and_return("log line 1\nlog line 2")
      expect(Clog).to receive(:emit).with("Postgres resource upgrade failed", instance_of(Hash)).and_call_original.twice

      expect { nx.upgrade_failed }.to nap(6 * 60 * 60).and not_change(Page, :count)
      expect(candidate.destroy_set?(cached: false)).to be false
      expect(primary.unfence_set?(cached: false)).to be true
    end

    it "does not count the candidate as a standby any more, because it may have been promoted" do
      pg.update(ha_type: PostgresResource::HaType::SYNC)
      MinioCluster.create(project_id: postgres_service_project.id, location_id: pg.location_id, name: "pgminio", admin_user: "root", admin_password: "root")
      candidate = create_server(version: "16", upgrade_candidate: true)
      standby = create_server(version: "16")
      nx.instance_variable_set(:@upgrade_candidate, candidate)
      expect(PostgresServer[primary.id].configure_hash[:configs][:synchronous_standby_names]).to include(candidate.ubid)
      expect(candidate.vm.sshable).to receive(:_cmd).with("sudo journalctl -u upgrade_postgres").and_return("")

      expect { nx.upgrade_failed }.to nap(6 * 60 * 60)
      hash = PostgresServer[primary.id].configure_hash
      expect(hash[:configs][:synchronous_standby_names]).to eq("'ANY 1 (#{standby.ubid})'")
      expect(hash[:physical_slots]).to eq([standby.ubid])
      expect(candidate.upgrade_failed_set?(cached: false)).to be true
    end

    it "unfences primary if it is fenced" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      nx.instance_variable_set(:@upgrade_candidate, candidate)
      allow(candidate.vm.sshable).to receive(:_cmd).and_return("")
      allow(Clog).to receive(:emit)

      expect { nx.upgrade_failed }.to nap(6 * 60 * 60)

      expect(primary.unfence_set?(cached: false)).to be true
    end

    it "does not unfence if primary is not fenced" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      nx.instance_variable_set(:@upgrade_candidate, candidate)
      primary.strand.update(label: "wait")
      allow(candidate.vm.sshable).to receive(:_cmd).and_return("")
      allow(Clog).to receive(:emit)

      expect { nx.upgrade_failed }.to nap(6 * 60 * 60)

      expect(primary.unfence_set?(cached: false)).to be false
    end
  end

  describe "#prune_servers" do
    before do
      strand.update(label: "prune_servers")
      pg.update(ha_type: "async")
    end

    it "destroys extra servers but keeps target_standby_count standbys" do
      representative = create_server(is_representative: true)
      keep_server = create_server
      extra_server = create_server
      unavailable_server = create_server
      unavailable_server.strand.update(label: "unavailable")
      recycling_server = create_server
      recycling_server.incr_recycle

      extra_server.update(created_at: Time.now - 120)
      keep_server.update(created_at: Time.now)

      expect { nx.prune_servers }.to hop("wait_prune_servers")

      expect(recycling_server.destroy_set?(cached: false)).to be true
      expect(unavailable_server.destroy_set?(cached: false)).to be true
      expect(extra_server.destroy_set?(cached: false)).to be true
      expect(representative.configure_set?(cached: false)).to be true
      expect(keep_server.configure_set?(cached: false)).to be true
      expect(keep_server.destroy_set?).to be false

      servers_to_destroy_ids = strand.stack.first["servers_to_destroy"]
      expect(servers_to_destroy_ids).to contain_exactly(recycling_server.id, unavailable_server.id, extra_server.id)
    end

    it "clears the one-shot aws maintenance window bypass" do
      create_server(is_representative: true)
      pg.incr_bypass_maintenance_window
      expect { nx.prune_servers }.to hop("wait_prune_servers")
      expect(pg.bypass_maintenance_window_set?(cached: false)).to be false
    end

    it "prefers servers on intended type when picking which standbys to keep" do
      create_server(is_representative: true)
      on_intended = create_server
      fallback = create_server
      on_intended.update(created_at: Time.now - 120)
      fallback.update(created_at: Time.now)
      # Change vm.family so display_size diverges from resource.target_vm_size,
      # mimicking a server that has fallen back to a different family.
      fallback.vm.update(family: "m6a")

      expect { nx.prune_servers }.to hop("wait_prune_servers")

      expect(fallback.destroy_set?(cached: false)).to be true
      expect(on_intended.destroy_set?(cached: false)).to be false
    end

    it "factors fallback_active? into the sort when both standbys survive needs_recycling?" do
      pg.update(ha_type: PostgresResource::HaType::ASYNC)
      create_server(is_representative: true)
      on_intended = create_server
      fallback = create_server
      fallback.vm.update(family: "m6a")
      # Semaphore makes the fallback pass needs_recycling? so the sort sees both.
      fallback.incr_ignore_instance_size_mismatch

      expect { nx.prune_servers }.to hop("wait_prune_servers")

      expect(fallback.destroy_set?(cached: false)).to be true
      expect(on_intended.destroy_set?(cached: false)).to be false
    end

    it "destroys servers with older versions" do
      old_server = create_server(version: "16")
      new_server = create_server(version: "17", is_representative: true)

      expect { nx.prune_servers }.to hop("wait_prune_servers")

      expect(old_server.destroy_set?(cached: false)).to be true
      expect(new_server.configure_set?(cached: false)).to be true

      servers_to_destroy_ids = strand.stack.first["servers_to_destroy"]
      expect(servers_to_destroy_ids).to contain_exactly(old_server.id)
    end
  end

  describe "#start_reindex" do
    it "registers a deadline of 15 minutes per database and hops to reindex" do
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX CONCURRENTLY i"], "postgres" => []}})

      expect { nx.start_reindex }.to hop("reindex")
      expect(Time.new(strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 30 * 60)
      expect(strand.stack.first["deadline_message"]).to eq("finish rebuilding indexes")
      expect(strand.stack.first["deadline_target"]).to eq("prune_servers")
    end
  end

  describe "#wait_prune_servers" do
    before do
      strand.update(label: "wait_prune_servers")
    end

    it "naps if servers to destroy still exist" do
      server_to_destroy = create_server
      strand.stack.first["servers_to_destroy"] = [server_to_destroy.id]
      strand.modified!(:stack)
      strand.save_changes

      expect { nx.wait_prune_servers }.to nap(30)
    end

    it "pops if all servers to destroy have been removed" do
      strand.stack.first["servers_to_destroy"] = [SecureRandom.uuid]
      strand.modified!(:stack)
      strand.save_changes

      expect { nx.wait_prune_servers }.to exit({"msg" => "postgres resource is converged"})
    end
  end

  describe "#reindex" do
    let(:primary) { create_server(is_representative: true) }
    let(:sshable) { nx.postgres_resource.representative_server.vm.sshable }
    let(:jobs) { {"app" => ["REINDEX INDEX i1", "REINDEX INDEX i2"], "it's" => ["REINDEX INDEX i3"]} }

    def unit(step) = "reindex_#{strand.ubid}_#{step}"

    before do
      strand.update(label: "reindex")
      primary
      refresh_frame(nx, new_values: {"reindex_jobs" => jobs})
    end

    it "naps until the primary is ready" do
      primary.strand.update(label: "configure")

      expect { nx.reindex }.to nap(5)
    end

    def psql(database) = ["sudo", "-u", "postgres", "psql", "-U", "postgres", "-X", "-q", "-d", database, "-v", "ON_ERROR_STOP=1"].shelljoin

    it "starts the first database, with its statements on stdin" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run #{unit(0)} #{psql("dbname='app'")}",
        stdin: "REINDEX INDEX i1;\nREINDEX INDEX i2;\n", log: true)

      expect { nx.reindex }.to nap(5)
    end

    it "quotes the database name for the next step" do
      refresh_frame(nx, new_values: {"reindex_step" => 1})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(1)}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run #{unit(1)} #{psql("dbname='it\\'s'")}",
        stdin: "REINDEX INDEX i3;\n", log: true)

      expect { nx.reindex }.to nap(5)
    end

    it "ends each statement once, so a block and a statement with its own semicolon also run" do
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => ["REINDEX INDEX i1;", refresh_versions]}})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run #{unit(0)} #{psql("dbname='app'")}",
        stdin: "REINDEX INDEX i1;\n#{refresh_versions.strip};\n", log: true)

      expect { nx.reindex }.to nap(5)
    end

    it "keeps a job with many statements out of the command line" do
      sqls = Array.new(45_000) { "REINDEX INDEX public.database_table_#{it}_field_#{it}_idx" }
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => sqls}})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run #{unit(0)} #{psql("dbname='app'")}", stdin: "#{sqls.join(";\n")};\n", log: true)

      expect { nx.reindex }.to nap(5)
    end

    it "naps while a database is in progress" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("InProgress")

      expect { nx.reindex }.to nap(5)
    end

    it "cleans up a finished database and moves to the next one" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean #{unit(0)}")

      expect { nx.reindex }.to nap(0)
      expect(strand.stack.first["reindex_step"]).to eq(1)
    end

    it "resolves a failure page when a database finishes" do
      page = Prog::PageNexus.assemble("reindex failed", ["PostgresReindexFailed", pg.id], pg.ubid, resource_id: pg.id).subject
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean #{unit(0)}")

      expect { nx.reindex }.to nap(0)
      expect(page.resolve_set?).to be true
    end

    it "pages with the end of the log when a database fails" do
      primary.incr_hold_lockout
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("Failed")
      expect(sshable).to receive(:_cmd).with("sudo journalctl -u #{unit(0)} -n 20 --no-pager").and_return("ERROR: could not create unique index\n")

      expect { nx.reindex }.to nap(60).and change(Page, :count).from(0).to(1)
      page = Page.from_tag_parts("PostgresReindexFailed", pg.id)
      expect(page.resource_id).to eq(pg.id)
      expect(page.summary).to end_with("reindex failed, primary locked out")
      expect(page.severity).to eq("critical")
      expect(strand.stack.first["reindex_step"]).to be_nil
    end

    it "pages at a lower severity when the primary is not locked out" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit(0)}").and_return("Failed")
      expect(sshable).to receive(:_cmd).with("sudo journalctl -u #{unit(0)} -n 20 --no-pager").and_return("ERROR: boom\n")

      expect { nx.reindex }.to nap(60).and change(Page, :count).from(0).to(1)
      page = Page.from_tag_parts("PostgresReindexFailed", pg.id)
      expect(page.summary).to end_with("reindex failed")
      expect(page.severity).to eq("error")
    end

    it "releases the lockout when every database is done" do
      primary.incr_hold_lockout
      refresh_frame(nx, new_values: {"reindex_step" => 2})

      expect { nx.reindex }.to hop("wait_lockout_release")
      expect(primary.hold_lockout_set?(cached: false)).to be false
      expect(primary.configure_set?(cached: false)).to be true
    end

    it "releases the lockout even if the jobs left after the failover only refresh versions" do
      primary.incr_hold_lockout
      refresh_frame(nx, new_values: {"reindex_jobs" => {"app" => [refresh_versions]}, "reindex_step" => 1})

      expect { nx.reindex }.to hop("wait_lockout_release")
      expect(primary.hold_lockout_set?(cached: false)).to be false
      expect(primary.configure_set?(cached: false)).to be true
    end

    it "hops to prune_servers when every database is done and the primary is not locked out" do
      refresh_frame(nx, new_values: {"reindex_step" => 2})

      expect { nx.reindex }.to hop("prune_servers")
      expect(primary.configure_set?(cached: false)).to be false
    end
  end

  describe "#wait_lockout_release" do
    let(:primary) { create_server(is_representative: true) }

    before do
      strand.update(label: "wait_lockout_release")
    end

    it "naps until the primary is configured" do
      primary.incr_configure
      expect { nx.wait_lockout_release }.to nap(5)
    end

    it "naps while the primary configures" do
      primary.strand.update(label: "configure")
      expect { nx.wait_lockout_release }.to nap(5)
    end

    it "hops to prune_servers once the primary is configured" do
      primary
      expect { nx.wait_lockout_release }.to hop("prune_servers")
    end
  end

  describe "#upgrade_candidate" do
    it "returns the upgrade candidate server" do
      candidate = create_server(version: "16", upgrade_candidate: true)
      expect(nx.upgrade_candidate).to eq(candidate)
    end
  end
end

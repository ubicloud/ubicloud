# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresServer do
  subject(:postgres_server) {
    described_class.create(
      timeline:, resource:, vm_id: vm.id, is_representative: true,
      synchronization_status: "ready", timeline_access: "push", version: "16",
    )
  }

  let(:project) { Project.create(name: "postgres-server") }
  let(:project_service) { Project.create(name: "postgres-service") }

  let(:timeline) { create_postgres_timeline(location_id: location.id) }

  let(:resource) { create_postgres_resource(project:, location_id: location.id) }

  let(:private_subnet) {
    PrivateSubnet.create(
      name: "postgres-subnet", project:, location:,
      net4: NetAddr::IPv4Net.parse("172.0.0.0/26"),
      net6: NetAddr::IPv6Net.parse("fdfa:b5aa:14a3:4a3d::/64"),
    )
  }

  let(:vm) { create_hosted_vm(project, private_subnet, "dummy-vm") }

  let(:location) {
    Location.create(
      name: "us-west-2",
      project:,
      display_name: "us-west-2",
      ui_name: "us-west-2",
      provider: "ubicloud",
      visible: true,
    )
  }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(project_service.id)
  end

  describe "#configure" do
    before do
      resource.update(cert_auth_users: [])
      MinioCluster.create(
        project_id: Config.postgres_service_project_id, location:, name: "pgminio", admin_user: "root", admin_password: "root",
      )
    end

    def create_standby_resource(suffix)
      pr = create_postgres_resource(project:, location_id: location.id)
      pr.update(ha_type: PostgresResource::HaType::SYNC)
      pr
    end

    it "does not set archival related configs if blob storage is not configured" do
      allow(Config).to receive(:postgres_service_project_id).and_return(nil)
      expect(postgres_server.configure_hash[:configs]).not_to include(:archive_mode, :archive_timeout, :archive_command, :synchronous_standby_names, :primary_conninfo, :recovery_target_time, :restore_command)
    end

    it "sets configs that are specific to primary" do
      expect(postgres_server.configure_hash[:configs]).to include(:archive_mode, :archive_timeout, :archive_command)
    end

    it "sets synchronized_standby_slots on Postgres 17" do
      postgres_server.update(version: "17")
      expect(postgres_server.configure_hash[:configs]).to include(:synchronized_standby_slots)
    end

    it "sets archive_command to use the walg daemon client" do
      expect(postgres_server.configure_hash[:configs]).to include(archive_command: "'/usr/bin/walg-daemon-client /tmp/wal-g wal-push %f'")
    end

    it "archives nothing while a restored server still has the timeline of its parent" do
      postgres_server.update(timeline_access: "fetch", is_representative: true)
      resource.update(restore_target: Time.now)
      expect(postgres_server.configure_hash[:configs]).to include(archive_mode: "on", archive_command: "''")
    end

    it "sets synchronous_standby_names for sync replication mode" do
      postgres_server
      resource.update(ha_type: PostgresResource::HaType::SYNC)

      described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "catching_up", timeline_access: "fetch", version: "16",
      )
      standby2 = described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby2").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )

      expect(postgres_server.configure_hash[:configs]).to include(synchronous_standby_names: "'ANY 1 (#{standby2.ubid})'")
    end

    it "does not wait for a standby that is being deleted, unless no other one is ready" do
      postgres_server
      resource.update(ha_type: PostgresResource::HaType::SYNC)
      standbys = Array.new(3) do |i|
        standby = create_postgres_server(resource:, timeline:, is_representative: false)
        standby.incr_destroy if i == 0
        standby.incr_destroying if i == 1
        standby
      end
      names = -> { described_class[postgres_server.id].configure_hash[:configs][:synchronous_standby_names] }

      expect(names.call).to eq("'ANY 1 (#{standbys[2].ubid})'")
      standbys[2].update(synchronization_status: "catching_up")
      expect(names.call).to include(standbys[0].ubid, standbys[1].ubid)
    end

    it "sets synchronous_standby_names as empty if there is no caught up standby" do
      resource.update(ha_type: PostgresResource::HaType::SYNC)

      described_class.create(
        timeline:, resource: create_standby_resource("1"), vm_id: create_hosted_vm(project, private_subnet, "standby1").id, is_representative: true,
        synchronization_status: "catching_up", timeline_access: "fetch", version: "16",
      )
      described_class.create(
        timeline:, resource: create_standby_resource("2"), vm_id: create_hosted_vm(project, private_subnet, "standby2").id, is_representative: true,
        synchronization_status: "catching_up", timeline_access: "fetch", version: "16",
      )

      expect(postgres_server.configure_hash[:configs]).not_to include(:synchronous_standby_names)
    end

    it "sets configs that are specific to standby" do
      postgres_server.timeline_access = "fetch"
      expect(postgres_server).to receive(:doing_pitr?).and_return(false).at_least(:once)
      expect(resource).to receive(:replication_connection_string)
      expect(postgres_server.configure_hash[:configs]).to include(:primary_conninfo, :restore_command)
    end

    it "keeps more WAL on standbys so the archive can be backfilled after a failover" do
      expect(postgres_server.configure_hash[:configs]).to include("wal_keep_size" => "96MB")

      postgres_server.timeline_access = "fetch"
      expect(resource).to receive(:replication_connection_string).with(application_name: postgres_server.ubid).twice
      expect(postgres_server.configure_hash[:configs]).to include("wal_keep_size" => "2GB")

      postgres_server.vm.update(family: "burstable")
      expect(postgres_server.configure_hash[:configs]).to include("wal_keep_size" => "512MB")
    end

    it "asks for the lockout pg_hba.conf while the server holds the lockout" do
      expect(postgres_server.configure_hash[:lockout]).to be false
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      postgres_server.incr_hold_lockout
      expect(postgres_server.reload.configure_hash[:lockout]).to be true
    end

    it "sets configs that are specific to PITR-by-time restore" do
      postgres_server.update(timeline_access: "fetch")
      resource.update(restore_target: Time.now)
      expect(postgres_server.configure_hash[:configs]).to include(:recovery_target_time, :restore_command)
    end

    it "keeps the fraction of a second in the recovery target" do
      postgres_server.update(timeline_access: "fetch")
      resource.update(restore_target: Time.utc(2026, 12, 28, 13, 24, 56, 745123))
      target = postgres_server.configure_hash[:configs][:recovery_target_time]
      expect(target).to match(/\A'2026-12-28 \d\d:\d\d:56\.745123 [+-]\d{4}'\z/)
      expect(Time.parse(target.delete("'"))).to eq(Time.utc(2026, 12, 28, 13, 24, 56, 745123))
    end

    it "omits recovery targets for unarchive: archive tail may sit in unarchived segment" do
      postgres_server.update(timeline_access: "fetch")
      postgres_server.incr_unarchive
      configs = postgres_server.configure_hash[:configs]
      expect(configs).to include(:restore_command)
      expect(configs).not_to include(:recovery_target_lsn)
      expect(configs).not_to include(:recovery_target_time)
    end

    it "sets primary_slot_name to ubid on standby when physical slot ready" do
      postgres_server.timeline_access = "fetch"
      expect(postgres_server.configure_hash.dig(:configs, :primary_slot_name)).to be_nil
      postgres_server.physical_slot_ready_id = postgres_server.id
      expect(postgres_server.configure_hash.dig(:configs, :primary_slot_name)).to eq("'#{postgres_server.ubid}'")
    end

    it "sets log_line_prefix for all instances" do
      expect(postgres_server.configure_hash[:configs]).to include("log_line_prefix" => "'%m [%p:%l] (%x,%v): host=%r,db=%d,user=%u,app=%a,client=%h '")
    end

    it "puts extra logging options for AWS" do
      location.update(provider: "aws")
      postgres_server.timeline_access = "push"
      expect(postgres_server.configure_hash[:configs]).to include(:log_connections, :log_disconnections)
    end

    it "sets allow_alter_system to off for version >= 17" do
      postgres_server.update(version: "17")
      expect(postgres_server.configure_hash[:configs]).to include("allow_alter_system" => "off")
    end

    describe "ssl_groups" do
      let(:mlkem_groups) { "'X25519MLKEM768:X25519:prime256v1'" }

      before { postgres_server.update(version: "18", image_family: "ubuntu-2604") }

      it "offers X25519MLKEM768 first, then the PostgreSQL default groups" do
        expect(postgres_server.configure_hash[:configs]).to include("ssl_groups" => mlkem_groups)
      end

      it "falls back to exactly the PostgreSQL 18 default groups" do
        default = Validation::PostgresConfigValidator.new("18").default("ssl_groups")
        expect(postgres_server.configure_hash[:configs]["ssl_groups"]).to eq("'X25519MLKEM768:#{default}'")
      end

      it "is set for versions after 18" do
        postgres_server.update(version: "19")
        expect(postgres_server.configure_hash[:configs]).to include("ssl_groups" => mlkem_groups)
      end

      it "is not set before PostgreSQL 18" do
        postgres_server.update(version: "17")
        expect(postgres_server.configure_hash[:configs]).not_to have_key("ssl_groups")
      end

      it "is not set on images whose OpenSSL lacks ML-KEM" do
        postgres_server.update(image_family: "ubuntu-2204")
        expect(postgres_server.configure_hash[:configs]).not_to have_key("ssl_groups")
      end

      it "leaves a customer's ssl_groups in the user config" do
        resource.update(user_config: {"ssl_groups" => "X25519"})
        configure_hash = postgres_server.configure_hash
        expect(configure_hash[:configs]).to include("ssl_groups" => mlkem_groups)
        expect(configure_hash[:user_config]["ssl_groups"]).to eq("X25519")
      end
    end

    it "enables lz4 compression for WAL and TOAST by default" do
      expect(postgres_server.configure_hash[:configs]).to include("wal_compression" => "lz4", "default_toast_compression" => "lz4")
    end

    it "sets max_wal_size to 4% of storage" do
      allow(postgres_server).to receive(:storage_size_gib).and_return(1875)
      expect(postgres_server.configure_hash[:configs]).to include("max_wal_size" => "75GB")
    end

    it "caps max_wal_size at 256GB for large-storage instances" do
      allow(postgres_server).to receive(:storage_size_gib).and_return(7500)
      expect(postgres_server.configure_hash[:configs]).to include("max_wal_size" => "256GB")
    end

    it "floors max_wal_size at 5GB for small-storage instances" do
      allow(postgres_server).to receive(:storage_size_gib).and_return(32)
      expect(postgres_server.configure_hash[:configs]).to include("max_wal_size" => "5GB")
    end

    it "sets recovery_init_sync_method to syncfs" do
      expect(postgres_server.configure_hash[:configs]).to include("recovery_init_sync_method" => "syncfs")
    end

    it "sources the max_connections default from the config validator schema" do
      expect(postgres_server.configure_hash[:configs]["max_connections"]).to eq(Validation::PostgresConfigValidator.new(postgres_server.version).default("max_connections").to_s)
    end

    it "lists only the subnet of the user NIC for pg_hba" do
      mgmt_subnet = PrivateSubnet.create(
        name: "mgmt-subnet", project: project_service, location:,
        net4: NetAddr::IPv4Net.parse("100.64.0.0/20"),
        net6: NetAddr::IPv6Net.parse("fd5a:0f1e:2b3c:4d5e::/64"),
      )
      Prog::Vnet::NicNexus.assemble(mgmt_subnet.id, name: "dummy-vm-mgmt-nic", is_management: true).subject.update(vm_id: vm.id)

      expect(postgres_server.configure_hash[:private_subnets]).to eq([{net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64"}])
    end

    it "sets strict_overcommit to true by default" do
      expect(postgres_server.configure_hash[:strict_overcommit]).to be true
    end

    it "sets strict_overcommit to false when skip_strict_memory_overcommit semaphore is set" do
      resource.incr_skip_strict_memory_overcommit
      expect(postgres_server.configure_hash[:strict_overcommit]).to be false
    end

    it "passes ubicloud.shared_memory_percent through to the guest config" do
      allow(postgres_server.vm).to receive(:memory_gib).and_return(32)
      resource.update(user_config: {"ubicloud.shared_memory_percent" => "50", "work_mem" => "32MB"})
      user_config = postgres_server.configure_hash[:user_config]
      expect(user_config["ubicloud.shared_memory_percent"]).to eq("50")
      expect(user_config["work_mem"]).to eq("32MB")
    end

    it "downgrades serializable default_transaction_isolation to repeatable read on standbys" do
      resource.update(user_config: {"default_transaction_isolation" => "serializable", "max_connections" => "100"})
      expect(postgres_server.configure_hash[:user_config]["default_transaction_isolation"]).to eq("serializable")
      postgres_server.timeline_access = "fetch"
      expect(postgres_server).to receive(:doing_pitr?).and_return(false).at_least(:once)
      allow(resource).to receive(:replication_connection_string).and_return("postgres://ubi_replication@host")
      expect(postgres_server.configure_hash[:user_config]["default_transaction_isolation"]).to eq("repeatable read")
      expect(postgres_server.configure_hash[:user_config]).to include("max_connections" => "100")
    end

    it "keeps non-serializable default_transaction_isolation on standbys" do
      resource.update(user_config: {"default_transaction_isolation" => "repeatable read"})
      postgres_server.timeline_access = "fetch"
      expect(postgres_server).to receive(:doing_pitr?).and_return(false).at_least(:once)
      allow(resource).to receive(:replication_connection_string).and_return("postgres://ubi_replication@host")
      expect(postgres_server.configure_hash[:user_config]).to have_key("default_transaction_isolation")
    end

    # max_workers is vcpus.clamp(3, 8), so 1c exercises the floor and 16c/48c
    # the cap. work_mem is 1/4 of VM memory split across those workers.
    {
      [1, 4] => {"autovacuum_vacuum_cost_limit" => "200", "autovacuum_naptime" => "60s", "autovacuum_max_workers" => "3", "autovacuum_work_mem" => "341MB"},
      [4, 16] => {"autovacuum_vacuum_cost_limit" => "200", "autovacuum_naptime" => "30s", "autovacuum_max_workers" => "4", "autovacuum_work_mem" => "1024MB"},
      [16, 64] => {"autovacuum_vacuum_cost_limit" => "800", "autovacuum_naptime" => "30s", "autovacuum_max_workers" => "8", "autovacuum_work_mem" => "2048MB"},
      [48, 192] => {"autovacuum_vacuum_cost_limit" => "2400", "autovacuum_naptime" => "30s", "autovacuum_max_workers" => "8", "autovacuum_work_mem" => "6144MB"},
    }.each do |(vcpus, memory_gib), scaled|
      it "scales the autovacuum GUCs for a #{vcpus}c/#{memory_gib}GB VM on PostgreSQL 18+" do
        postgres_server.update(version: "18")
        allow(postgres_server.vm).to receive_messages(vcpus:, memory_gib:)
        expect(postgres_server.configure_hash[:configs]).to include(scaled.merge(
          "autovacuum_vacuum_cost_delay" => "2ms",
          "autovacuum_vacuum_max_threshold" => "50000000",
        ))
      end
    end

    # The trigger thresholds are deliberately left at the PostgreSQL defaults of
    # 0.2. Lowering them to 0.1 doubles how often a large table becomes eligible,
    # and vacuum I/O scales with the number of passes rather than with the amount
    # of garbage each pass finds, because a pass re-reads most of the heap either
    # way. Benchmarking showed that halving them was the dominant cause of the
    # extra I/O, while cost_limit was already saturating the disk.
    it "leaves the autovacuum trigger scale factors at the PostgreSQL defaults" do
      postgres_server.update(version: "18")
      allow(postgres_server.vm).to receive_messages(vcpus: 16, memory_gib: 64)
      configs = postgres_server.configure_hash[:configs]
      expect(configs).not_to have_key("autovacuum_vacuum_scale_factor")
      expect(configs).not_to have_key("autovacuum_vacuum_insert_scale_factor")
    end

    it "applies the reloadable autovacuum defaults below PostgreSQL 18" do
      expect(postgres_server.version).to eq("16")
      allow(postgres_server.vm).to receive_messages(vcpus: 16, memory_gib: 64)
      expect(postgres_server.configure_hash[:configs]).to include(
        "autovacuum_vacuum_cost_delay" => "2ms",
        "autovacuum_vacuum_cost_limit" => "800",
        "autovacuum_naptime" => "30s",
      )
    end

    it "omits the restart-only and 18-only autovacuum GUCs below PostgreSQL 18" do
      expect(postgres_server.version).to eq("16")
      configs = postgres_server.configure_hash[:configs]
      expect(configs).not_to have_key("autovacuum_max_workers")
      expect(configs).not_to have_key("autovacuum_vacuum_max_threshold")
    end

    it "sizes autovacuum_work_mem for the workers that actually run below PostgreSQL 18" do
      expect(postgres_server.version).to eq("16")
      allow(postgres_server.vm).to receive_messages(vcpus: 48, memory_gib: 192)
      configs = postgres_server.configure_hash[:configs]
      # Three workers is the pre-18 default and the count we leave in place, so
      # the three together stay within 1/4 of VM memory. Sizing off the scaled
      # count instead would drop this below the maintenance_work_mem these
      # servers inherit today.
      expect(configs).to include("autovacuum_work_mem" => "16384MB")
      expect(configs["autovacuum_work_mem"].to_i).to be > configs["maintenance_work_mem"].to_i
    end

    it "lets a customer user_config value override the scaled autovacuum default per-GUC" do
      allow(postgres_server.vm).to receive_messages(vcpus: 4, memory_gib: 16)
      resource.update(user_config: {"autovacuum_vacuum_cost_limit" => "9999"})
      result = postgres_server.configure_hash
      # The scaled default stays in the platform configs layer while the customer
      # value goes to user_config; the config renderer loads the platform file
      # first, so the customer value is the one that takes effect.
      expect(result[:configs]).to include("autovacuum_vacuum_cost_limit" => "200")
      expect(result[:user_config]["autovacuum_vacuum_cost_limit"]).to eq("9999")
    end
  end

  describe "restart-sensitive parameter handling" do
    let(:standby) {
      described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16", is_representative: false,
      )
    }

    let(:psql_command) { "PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'" }
    let(:settings_query) { %(SELECT "name", "setting" FROM "pg_settings" WHERE ("name" IN ('max_connections', 'max_worker_processes', 'max_wal_senders', 'max_prepared_transactions', 'max_locks_per_transaction'))) }

    def running(values)
      PostgresServer::RESTART_SENSITIVE_PARAMS.zip(values).to_h
    end

    def running_csv(values)
      running(values).map { |name, value| "#{name},#{value}" }.join("\n")
    end

    describe "#replication_parent_server" do
      it "is nil for a standalone primary" do
        expect(postgres_server.replication_parent_server).to be_nil
      end

      it "is the resource representative for an HA standby" do
        postgres_server
        expect(standby.replication_parent_server).to eq(postgres_server)
      end

      it "is the parent resource's representative for a read replica representative" do
        postgres_server
        replica_resource = create_postgres_resource(project:, location_id: location.id)
        replica_resource.update(parent_id: resource.id)
        replica = described_class.create(
          timeline:, resource_id: replica_resource.id, vm_id: create_hosted_vm(project, private_subnet, "replica").id,
          synchronization_status: "ready", timeline_access: "fetch", version: "16", is_representative: true,
        )
        expect(replica.replication_parent_server).to eq(postgres_server)
      end
    end

    describe "#replication_child_servers" do
      it "is empty for a non-representative server" do
        expect(standby.replication_child_servers).to eq([])
      end

      it "includes HA standbys and read replica representatives" do
        postgres_server
        standby
        replica_resource = create_postgres_resource(project:, location_id: location.id)
        replica_resource.update(parent_id: resource.id)
        replica = described_class.create(
          timeline:, resource_id: replica_resource.id, vm_id: create_hosted_vm(project, private_subnet, "replica").id,
          synchronization_status: "ready", timeline_access: "fetch", version: "16", is_representative: true,
        )
        expect(postgres_server.replication_child_servers).to contain_exactly(standby, replica)
      end
    end

    describe "#restart_sensitive_target_values" do
      it "uses schema defaults when not overridden" do
        expect(postgres_server.restart_sensitive_target_values["max_connections"]).to eq(500)
      end

      it "uses the user override when present" do
        resource.update(user_config: {"max_connections" => "200"})
        expect(postgres_server.restart_sensitive_target_values["max_connections"]).to eq(200)
      end
    end

    describe "#restart_sensitive_running_values" do
      it "parses the queried settings" do
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv([500, 8, 10, 0, 64]))
        expect(postgres_server.restart_sensitive_running_values).to eq(running([500, 8, 10, 0, 64]))
      end

      it "returns nil when a parameter is missing" do
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return("max_connections,500")
        expect(postgres_server.restart_sensitive_running_values).to be_nil
      end

      it "returns nil when the query times out" do
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_raise(Sshable::SshTimeout.new("boom", "", "", nil, nil))
        expect(postgres_server.restart_sensitive_running_values).to be_nil
      end

      it "returns nil when postgres is not accepting connections" do
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_raise(Sshable::SshError.new(psql_command, "", "connection refused", 2, nil))
        expect(postgres_server.restart_sensitive_running_values).to be_nil
      end
    end

    describe "#restart_sensitive_params_safe?" do
      it "is safe for a standalone primary with no neighbours" do
        expect(postgres_server.restart_sensitive_params_safe?).to be true
      end

      it "blocks a standby decrease until the primary has the lower value" do
        postgres_server
        resource.update(user_config: {"max_connections" => "200"})
        primary_sshable = standby.replication_parent_server.vm.sshable
        expect(primary_sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv([500, 8, 10, 0, 64]))
        expect(standby.restart_sensitive_params_safe?).to be false
      end

      it "allows a standby decrease once the primary already has the lower value" do
        postgres_server
        resource.update(user_config: {"max_connections" => "200"})
        primary_sshable = standby.replication_parent_server.vm.sshable
        expect(primary_sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv([200, 8, 10, 0, 64]))
        expect(standby.restart_sensitive_params_safe?).to be true
      end

      it "blocks a primary increase until the standby has the higher value" do
        standby
        resource.update(user_config: {"max_connections" => "800"})
        child_sshable = postgres_server.replication_child_servers.first.vm.sshable
        expect(child_sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv([500, 8, 10, 0, 64]))
        expect(postgres_server.restart_sensitive_params_safe?).to be false
      end

      it "allows a primary increase once the standby already has the higher value" do
        standby
        resource.update(user_config: {"max_connections" => "800"})
        child_sshable = postgres_server.replication_child_servers.first.vm.sshable
        expect(child_sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv([800, 8, 10, 0, 64]))
        expect(postgres_server.restart_sensitive_params_safe?).to be true
      end

      it "skips neighbours whose running values cannot be read" do
        standby
        resource.update(user_config: {"max_connections" => "800"})
        child_sshable = postgres_server.replication_child_servers.first.vm.sshable
        expect(child_sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_raise(Sshable::SshTimeout.new("boom", "", "", nil, nil))
        expect(postgres_server.restart_sensitive_params_safe?).to be true
      end
    end
  end

  describe "#user_config" do
    it "leaves ubicloud.shared_memory_percent alone when the VM has the memory for it" do
      allow(postgres_server.vm).to receive(:memory_gib).and_return(32)
      resource.update(user_config: {"ubicloud.shared_memory_percent" => "75"})
      expect(postgres_server.user_config["ubicloud.shared_memory_percent"]).to eq("75")
    end

    it "bounds ubicloud.shared_memory_percent against the VM this server actually runs on" do
      # A scale up to 32 GiB has been requested, so the stored 75 is valid for
      # target_vm_size, but this server is still on the 8 GiB VM.
      allow(postgres_server.vm).to receive(:memory_gib).and_return(8)
      resource.update(user_config: {"ubicloud.shared_memory_percent" => "75"})
      expect(postgres_server.user_config["ubicloud.shared_memory_percent"]).to eq("50")
    end

    it "treats 16 GiB as below the threshold" do
      allow(postgres_server.vm).to receive(:memory_gib).and_return(16)
      resource.update(user_config: {"ubicloud.shared_memory_percent" => "75"})
      expect(postgres_server.user_config["ubicloud.shared_memory_percent"]).to eq("50")
    end

    it "leaves the config untouched when the percent is unset" do
      resource.update(user_config: {"work_mem" => "32MB"})
      expect(postgres_server.user_config).to eq({"work_mem" => "32MB"})
    end
  end

  describe "#trigger_failover" do
    it "logs error when server is not primary" do
      expect(postgres_server).to receive(:is_representative).and_return(false)
      expect(Clog).to receive(:emit).with("Cannot trigger failover on a non-representative server", instance_of(Hash))
      expect(postgres_server.trigger_failover(mode: "planned")).to be false
    end

    it "logs error when no suitable standby found" do
      expect(postgres_server).to receive(:is_representative).and_return(true)
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server).to receive(:failover_target).with(mode: "planned").and_return(nil)
      expect(Clog).to receive(:emit).with("No suitable standby found for failover", instance_of(Hash))
      expect(postgres_server.trigger_failover(mode: "planned")).to be false
    end

    it "returns true only when failover is successfully triggered" do
      standby = described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server).to receive(:failover_target).with(mode: "planned").and_return(standby)
      expect(standby).to receive(:incr_planned_take_over)
      expect(postgres_server.trigger_failover(mode: "planned")).to be true
    end

    it "requests a timeline switch on promote when switch_timeline is set" do
      standby = described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby-switch").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server).to receive(:failover_target).with(mode: "planned").and_return(standby)
      expect(standby).to receive(:incr_switch_timeline_on_promote)
      expect(standby).to receive(:incr_planned_take_over)
      expect(postgres_server.trigger_failover(mode: "planned", switch_timeline: true)).to be true
    end

    it "holds the standby in lockout when lockout is set" do
      standby = described_class.create(
        timeline:, resource:, vm_id: create_hosted_vm(project, private_subnet, "standby-lockout").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).and_return("t,1/5,1/5,00000001\n")
      expect(postgres_server.trigger_failover(mode: "unplanned", lockout: true)).to be true
      expect(standby.hold_lockout_set?).to be true
      expect(standby.unplanned_take_over_set?).to be true
    end
  end

  it "#read_replica?" do
    expect(postgres_server.resource).to receive(:read_replica?).and_return(true)
    expect(postgres_server).to be_read_replica
    expect(postgres_server.resource).to receive(:read_replica?).and_return(false)
    expect(postgres_server).not_to be_read_replica
  end

  describe "#fallback_active?" do
    before { Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait") }

    it "is false when the ignore_instance_size_mismatch semaphore is not set" do
      expect(postgres_server).not_to be_fallback_active
    end

    it "is true when the ignore_instance_size_mismatch semaphore is set" do
      postgres_server.incr_ignore_instance_size_mismatch
      expect(postgres_server).to be_fallback_active
    end
  end

  describe "#fallback_eligible?" do
    let(:aws_vm) { instance_double(Vm, location: instance_double(Location, aws?: true)) }
    let(:metal_vm) { instance_double(Vm, location: instance_double(Location, aws?: false)) }

    it "is false when the vm is not on AWS" do
      allow(postgres_server).to receive(:vm).and_return(metal_vm)
      expect(postgres_server).not_to be_fallback_eligible
    end

    it "is false when the project feature flag is off" do
      allow(postgres_server).to receive(:vm).and_return(aws_vm)
      allow(resource).to receive(:project).and_return(instance_double(Project, get_ff_postgres_instance_type_fallback: false))
      expect(postgres_server).not_to be_fallback_eligible
    end

    it "is false when recycle_by_user_request is set" do
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      allow(postgres_server).to receive(:vm).and_return(aws_vm)
      allow(resource).to receive(:project).and_return(instance_double(Project, get_ff_postgres_instance_type_fallback: true))
      postgres_server.incr_recycle_by_user_request
      expect(postgres_server).not_to be_fallback_eligible
    end

    it "is true when AWS, flag is on, and no user recycle is set" do
      allow(postgres_server).to receive(:vm).and_return(aws_vm)
      allow(resource).to receive(:project).and_return(instance_double(Project, get_ff_postgres_instance_type_fallback: true))
      expect(postgres_server).to be_fallback_eligible
    end
  end

  describe "#needs_recycling?" do
    before do
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      allow(postgres_server).to receive(:vm).and_return(instance_double(Vm, display_size: "r6gd.large", vm_storage_volumes: []))
      allow(resource).to receive_messages(target_vm_size: "r6gd.large", target_storage_size_gib: 0, target_version: postgres_server.version)
    end

    it "does not recycle on instance size mismatch when ignore_instance_size_mismatch is set" do
      allow(resource).to receive(:target_vm_size).and_return("r8gd.large")
      postgres_server.incr_ignore_instance_size_mismatch
      expect(postgres_server.needs_recycling?).to be false
    end

    it "recycles on instance size mismatch when ignore_instance_size_mismatch is not set" do
      allow(resource).to receive(:target_vm_size).and_return("r8gd.large")
      expect(postgres_server.needs_recycling?).to be true
    end

    it "recycles on storage size mismatch even when ignore_instance_size_mismatch is set" do
      allow(resource).to receive(:target_storage_size_gib).and_return(100)
      postgres_server.incr_ignore_instance_size_mismatch
      expect(postgres_server.needs_recycling?).to be true
    end

    it "translates burstable to hobby when comparing vm.display_size to resource.target_vm_size" do
      allow(postgres_server).to receive(:vm).and_return(instance_double(Vm, display_size: "burstable-2", vm_storage_volumes: []))
      allow(resource).to receive(:target_vm_size).and_return("hobby-2")
      expect(postgres_server.needs_recycling?).to be false
    end

    it "recycles when the image family does not match the resource's target" do
      expect(postgres_server.needs_recycling?).to be false
      resource.update(target_image_family: "ubuntu-2604")
      expect(postgres_server.needs_recycling?).to be true
    end
  end

  describe "#diverged_from?" do
    it "compares the position of the standby with the point where the primary branched off its timeline" do
      standby = described_class.create(timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "s1").id, synchronization_status: "ready", timeline_access: "fetch", version: "16")
      history = "0000000A,\"8\t0/1000000\tx\n9\t0/3000000\tx\n\"\n"
      {
        ["00000001,", "0/4000000,00000001"] => false,
        ["00000001,", "0/4000000,00000002"] => true,
        [history, "0/2000000,00000009"] => false,
        [history, "0/3000001,00000009"] => true,
        [history, "0/2000000,00000008"] => true,
        [history, "0/4000000,0000000A"] => false,
        [history, "0/2000000,00000007"] => true,
        [history, ",00000009"] => false,
        [history, "0/4000000,"] => false,
      }.each do |(primary_result, standby_result), diverged|
        expect(postgres_server.vm.sshable).to receive(:_cmd).and_return(primary_result)
        expect(standby.vm.sshable).to receive(:_cmd).and_return(standby_result)
        expect(standby.diverged_from?(postgres_server)).to be diverged
      end
    end

    it "goes by the control file if Postgres is down, as it does not start on a server that has replayed too much" do
      history = "0000000A,\"8\t0/1000000\tx\n9\t0/3000000\tx\n\"\n"
      {["0/3000001", 9] => true, ["0/3000000", 9] => false, ["0/2000000", 7] => true, ["0/0", 0] => false}.each do |(lsn, timeline_number), diverged|
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_read_file/, timeout: 5).and_return(history).ordered
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_replay_lsn/, timeout: 5).and_raise(Sshable::SshError.new("psql", "", "", 2, nil)).ordered
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(/systemctl show/, timeout: 15).and_return("failed\n").ordered
        expect(postgres_server.vm.sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15).and_return("Database cluster state:               in archive recovery\nMinimum recovery ending location:     #{lsn}\nMin recovery ending loc's timeline:   #{timeline_number}\n").ordered
        expect(postgres_server.diverged_from?(postgres_server)).to be diverged
      end
    end

    it "raises if the position of a server cannot be read although Postgres is not down" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).and_return("active\n")
      expect(postgres_server).to receive(:run_query).and_raise(Sshable::SshTimeout.new("psql", "", "", nil, nil))
      expect { postgres_server.replay_position }.to raise_error(Sshable::SshTimeout)
    end
  end

  describe "#stopped_in_recovery?" do
    def expect_control_state(state)
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("systemctl show --property ActiveState --value postgresql@16-main", timeout: 15).and_return("inactive\n")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo -u postgres /usr/lib/postgresql/16/bin/pg_controldata -D /dat/16/data", timeout: 15).and_return("Database cluster state:               #{state}\n")
    end

    it "is true only for a standby that stopped before a promotion" do
      {"in archive recovery" => true, "shut down in recovery" => true, "in production" => false, "shut down" => false}.each do |state, expected|
        expect_control_state(state)
        expect(postgres_server.stopped_in_recovery?).to be expected
      end
    end

    it "is false while Postgres runs, as it could still be promoted" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).and_return("active\n")
      expect(postgres_server.stopped_in_recovery?).to be false
    end

    it "is false if the server cannot be asked" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect(postgres_server.stopped_in_recovery?).to be false
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(/systemctl/, timeout: 15).and_return("failed\n")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15).and_raise(Sshable::SshError.new("", "", "", 1, nil))
      expect(postgres_server.stopped_in_recovery?).to be false
    end
  end

  describe "#lockout_reversible?" do
    before { Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait_locked_out") }

    it "requires that a VM without a host can be reached" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("true").and_return("")
      expect(postgres_server.lockout_reversible?).to be true
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
      expect(postgres_server.lockout_reversible?).to be false
    end

    it "asks the host whether the VM runs, as its link is down" do
      vm.update(vm_host_id: create_vm_host(location_id: location.id).id)
      expect(postgres_server.vm.vm_host.sshable).to receive(:_cmd).with("systemctl show --property ActiveState --value #{vm.inhost_name}", timeout: 5).and_return("active\n", "inactive\n")
      expect([postgres_server.lockout_reversible?, postgres_server.lockout_reversible?]).to eq([true, false])
      expect(postgres_server.vm.vm_host.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect(postgres_server.lockout_reversible?).to be false
    end

    it "is false without a network interface for the clients, although the VM can be reached" do
      postgres_server.strand.update(stack: [{"interface_removed" => true}])
      expect(postgres_server.vm.sshable).not_to receive(:_cmd)
      expect(postgres_server.lockout_reversible?).to be false
    end

    it "is false once the promotion of another server was requested" do
      postgres_server.update(synchronization_status: "catching_up")
      expect(postgres_server.vm.sshable).not_to receive(:_cmd)
      expect(postgres_server.lockout_reversible?).to be false
    end
  end

  describe "#failover_target" do
    def add_standby(name, position = nil, label: "wait", slot: true, image_family: "ubuntu-2204", family: nil, target: resource)
      standby = described_class.create(
        timeline:, resource_id: target.id, vm_id: create_hosted_vm(project, private_subnet, name).id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16", image_family:,
        physical_slot_ready_id: (postgres_server.id if slot),
      )
      standby.vm.update(family:) if family
      Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label:)
      positions[standby.id] = position
      standby
    end

    def failover_target(mode: "unplanned")
      server = described_class[postgres_server.id]
      server.resource.servers.each do |s|
        case (position = positions[s.id])
        when nil
          expect(s.vm.sshable).not_to receive(:_cmd)
        when Exception
          expect(s.vm.sshable).to receive(:_cmd).and_raise(position)
        else
          expect(s.vm.sshable).to receive(:_cmd).with(/statement_timeout\\=3s psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,#{position},00000001\n")
        end
      end
      server.failover_target(mode:)
    end

    def synchronous(*standbys)
      postgres_server.update(synchronous_standby_ids: Sequel.pg_array(standbys.map(&:id), :uuid))
    end

    def blocked_page
      Page.from_tag_parts("PGFailoverBlocked", resource.id)
    end

    let(:positions) { {} }

    before do
      resource.update(target_version: "16", target_vm_size: "standard-2", target_storage_size_gib: 0, target_image_family: "ubuntu-2204")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
    end

    it "returns nil if there is no standby" do
      expect(failover_target).to be_nil
      expect(blocked_page).to be_nil
    end

    it "does not consider standbys that are still catching up" do
      add_standby("s1", label: "wait_catch_up")
      expect(failover_target).to be_nil
    end

    it "pages if the only standby is still catching up, and names it" do
      catching_up = add_standby("s1", label: "wait_catch_up")
      expect(failover_target(mode: "planned")).to be_nil
      expect(blocked_page).to be_nil
      expect(failover_target).to be_nil
      expect(blocked_page.summary).to include("no standby is ready, set force_take_over on #{catching_up.ubid}")
    end

    it "takes a ready standby that waits for the primary to confirm it, but only if the primary is down" do
      waiting = add_standby("s1", "1/5,1/5", label: "wait_synchronization")
      expect(failover_target.id).to eq(waiting.id)

      positions[waiting.id] = nil
      expect(failover_target(mode: "planned")).to be_nil

      waiting.update(synchronization_status: "catching_up")
      expect(failover_target).to be_nil
    end

    it "prefers the newer timeline, because a standby left on an old one can have a higher LSN" do
      diverged = add_standby("s1", "1/9,1/9")
      following = add_standby("s2", "1/5,1/5")
      server = described_class[postgres_server.id]
      {diverged => "t,1/9,1/9,00000009\n", following => "t,1/5,1/5,0000000A\n"}.each do |standby, position|
        expect(server.resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).and_return(position)
      end
      expect(server.failover_target.id).to eq(following.id)
    end

    it "prefers the highest LSN over a ready physical slot" do
      add_standby("s1", "1/5,1/5")
      ahead = add_standby("s2", "1/10,1/10", slot: false)
      expect(failover_target.id).to eq(ahead.id)
    end

    it "prefers a ready physical slot, then a server that needs no recycling, then the newer family at equal LSNs" do
      add_standby("s1", "1/5,1/5", slot: false)
      slot_ready = add_standby("s2", "1/5,1/5")
      expect(failover_target.id).to eq(slot_ready.id)

      slot_ready.incr_recycle
      fresh = add_standby("s3", "1/5,1/5")
      expect(failover_target.id).to eq(fresh.id)

      fresh.incr_ignore_instance_size_mismatch
      intended = add_standby("s4", "1/5,1/5")
      expect(failover_target.id).to eq(intended.id)

      newer = add_standby("s5", "1/5,1/5")
      [slot_ready, fresh, intended].each { it.vm.update(family: "r6gd") }
      newer.vm.update(family: "r8gd")
      [fresh, intended, newer].each(&:incr_recycle)
      fresh.decr_ignore_instance_size_mismatch
      expect(failover_target.id).to eq(newer.id)
    end

    it "ignores a standby whose position is not known, instead of raising or reading it as zero" do
      readable = add_standby("s1", "1/5,1/5")
      add_standby("s2", Errno::ECONNREFUSED.new)
      add_standby("s3", Sshable::SshTimeout.new("", "", "", nil, nil))
      add_standby("s4", ",1/10")
      add_standby("s5", ",")
      expect(failover_target.id).to eq(readable.id)
    end

    it "returns nil if no position is known" do
      add_standby("s1", Errno::ECONNREFUSED.new)
      expect(failover_target).to be_nil
    end

    it "does not take a server that is no longer in recovery" do
      add_standby("s1", nil)
      server = described_class[postgres_server.id]
      expect(server.resource.servers.last.vm.sshable).to receive(:_cmd).and_return("f,1/5,1/5,00000001\n")
      expect(server.failover_target).to be_nil
    end

    it "only considers standbys on the image family of the representative" do
      resource.update(target_image_family: "ubuntu-2604")
      add_standby("s1", image_family: "ubuntu-2604")
      old_family = add_standby("s2", "1/5,1/5")
      expect(failover_target.id).to eq(old_family.id)
    end

    describe "with sync replication" do
      before { resource.update(ha_type: PostgresResource::HaType::SYNC) }

      it "returns the standby that has everything any synchronous standby has" do
        behind = add_standby("s1", "1/5,1/5")
        ahead = add_standby("s2", "1/0,1/10")
        synchronous(behind, ahead)
        expect(failover_target.id).to eq(ahead.id)
        expect(blocked_page).to be_nil
      end

      it "returns nil and pages if a synchronous standby that may be ahead cannot be read" do
        known = add_standby("s1", "1/5,1/5")
        unknown = add_standby("s2", Errno::ECONNREFUSED.new)
        synchronous(known, unknown)
        expect(failover_target).to be_nil
        expect(blocked_page.severity).to eq("critical")
        expect(blocked_page.summary).to include("cannot read the position of #{unknown.ubid}")
      end

      it "counts a synchronous standby that cannot take over itself" do
        known = add_standby("s1", "1/5,1/5")
        ["unavailable", "wait"].each do |label|
          other = add_standby("s2-#{label}", "1/6,1/6", label:, image_family: (label == "wait") ? "ubuntu-2604" : "ubuntu-2204")
          synchronous(known, other)
          expect(failover_target).to be_nil
          expect(blocked_page.summary).to include("#{other.ubid} is ahead of #{known.ubid}, but cannot take over")
          positions[other.id] = "1/5,1/5"
          expect(failover_target.id).to eq(known.id) if label == "unavailable"
          positions[other.id] = nil
        end
      end

      it "returns nil if a synchronous standby was deleted before the primary stopped waiting for it" do
        known = add_standby("s1", "1/5,1/5")
        synchronous(known, described_class.new_with_id)
        expect(failover_target).to be_nil
      end

      it "goes by the position that a deleted synchronous standby left behind" do
        known = add_standby("s1", "1/5,1/5")
        deleted_id = described_class.generate_uuid
        postgres_server.update(synchronous_standby_ids: Sequel.pg_array([known.id, deleted_id], :uuid))
        {"00000001/1/6" => nil, "00000001/1/5" => known.id}.each do |lsn, target_id|
          postgres_server.update(fenced_standby_lsns: Sequel.pg_jsonb_wrap({deleted_id => lsn}))
          expect(failover_target&.id).to eq(target_id)
        end
      end

      it "ignores the position of a standby that could not acknowledge anything" do
        known = add_standby("s1", "1/5,1/5")
        add_standby("s2", Errno::ECONNREFUSED.new)
        synchronous(known)
        expect(failover_target.id).to eq(known.id)
      end

      it "takes the best standby it can read if the primary never had a synchronous one, as its commits were not protected" do
        add_standby("s1", "1/5,1/5")
        ahead = add_standby("s2", "1/6,1/6")
        add_standby("s3", Errno::ECONNREFUSED.new)
        expect(failover_target.id).to eq(ahead.id)
        expect(blocked_page).to be_nil
      end

      it "does not take a standby that has not caught up with the new primary yet" do
        add_standby("s1").update(synchronization_status: "catching_up")
        expect(failover_target).to be_nil
      end

      it "returns nil if every position is known, but no candidate can be promoted" do
        candidate = add_standby("s1", Errno::ECONNREFUSED.new)
        other = add_standby("s2", "1/5,1/5", label: "unavailable")
        synchronous(other)
        expect(candidate.strand.label).to eq("wait")
        expect(failover_target).to be_nil
        expect(blocked_page.summary).to include("no standby can take over")
      end
    end

    describe "with async replication" do
      before { resource.update(ha_type: PostgresResource::HaType::ASYNC) }

      def observe_primary(lsn, seconds_ago)
        postgres_server.update_last_known_lsn(lsn)
        postgres_server.lsn_monitor_ds.update(observed_at: Time.now - seconds_ago)
      end

      it "returns nil and pages when the position of the primary, or its age, is unknown" do
        add_standby("s1", "1/10,1/10")
        expect(failover_target).to be_nil
        DB[:postgres_lsn_monitor].insert(postgres_server_id: postgres_server.id, last_known_lsn: "1/11")
        expect(failover_target).to be_nil
        expect(blocked_page.summary).to include("the last position of #{postgres_server.ubid} is not known")
      end

      it "returns nil and pages if the lsn difference is too high" do
        standby = add_standby("s1", "1/10,1/10")
        observe_primary("2/0", 5)
        expect(failover_target).to be_nil
        expect(blocked_page.summary).to include("the best standby is 4095 MB behind #{postgres_server.ubid}, set force_take_over on #{standby.ubid}")
      end

      it "returns nil if the position was already old when the outage was detected" do
        add_standby("s1", "1/10,1/10")
        observe_primary("1/11", 100)
        expect(failover_target).to be_nil
        expect(blocked_page.summary).to include("was read 100 seconds before the outage was detected")
      end

      it "does not count the time since the outage was detected" do
        standby = add_standby("s1", "1/10,1/10")
        observe_primary("1/11", 600)
        Semaphore.create(name: "checkup", strand_id: postgres_server.id) { it.id = UBID.generate_from_time(UBID::TYPE_SEMAPHORE, Time.now - 560).to_uuid }
        expect(failover_target.id).to eq(standby.id)
      end

      it "does not page for a planned failover that has to wait" do
        add_standby("s1", "1/10,1/10")
        postgres_server.strand.update(label: "wait_in_fence")
        expect(failover_target(mode: "planned")).to be_nil
        expect(blocked_page).to be_nil
      end

      it "returns the standby with the highest lsn if the lsn difference is not high" do
        add_standby("s1", "1/5,1/5")
        ahead = add_standby("s2", "1/10,1/10")
        observe_primary("1/11", 40)
        expect(failover_target.id).to eq(ahead.id)
      end
    end

    describe "for a planned failover" do
      it "skips a standby needing recycling" do
        add_standby("s1").incr_recycle
        expect(failover_target(mode: "planned")).to be_nil
      end

      it "returns nil when no standby has its physical slot ready" do
        add_standby("s1", slot: false)
        expect(failover_target(mode: "planned")).to be_nil
      end

      it "waits for the logical slots to be synced on the standby" do
        standby = add_standby("s1")
        postgres_server.update(version: "17")
        standby.update(version: "17")
        resource.update(target_version: "17")
        slots = "slot1,1/5,\n"
        ["", "slot1,1/5\n"].each do |synced|
          server = described_class[postgres_server.id]
          server.resource.representative_server
          expect(server.vm.sshable).to receive(:_cmd).and_return("0\n", slots).twice
          expect(server.resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).and_return("t,1/5,1/5,00000001\n", synced).twice
          expect(server.failover_target(mode: "planned")&.id).to eq((standby.id unless synced.empty?))
        end
      end
    end

    describe "after an upgrade" do
      let(:upgraded) { add_standby("s1", slot: false).update(version: "17", timeline_access: "push") }

      before do
        resource.update(target_version: "17", ha_type: PostgresResource::HaType::ASYNC)
        postgres_server.strand.update(label: "wait_in_fence")
        postgres_server.update_last_known_lsn("1/5")
        postgres_server.lsn_monitor_ds.update(observed_at: Time.now - 30 * 60)
        upgraded
      end

      def answered_target(answer, mode: "planned")
        server = described_class[postgres_server.id]
        expectation = expect(server.resource.servers.find { it.id == upgraded.id }.vm.sshable).to receive(:_cmd).with(/statement_timeout\\=3s psql/, stdin: /\ASELECT pg_is_in_recovery\(\)/, timeout: 5)
        answer.is_a?(Exception) ? expectation.and_raise(answer) : expectation.and_return(answer)
        server.failover_target(mode:)
      end

      it "returns the upgraded server, although it does not follow the fenced primary any more" do
        expect(answered_target("f\n").id).to eq(upgraded.id)
        upgraded.incr_recycle
        expect(answered_target("f\n").id).to eq(upgraded.id)
      end

      it "waits until the upgraded server answers that it accepts writes" do
        expect(answered_target("t\n")).to be_nil
        expect(answered_target(Errno::ECONNREFUSED.new)).to be_nil
        expect(blocked_page).to be_nil
      end

      it "does not return the upgraded server in an unplanned failover" do
        expect(answered_target("f,,,00000001\n", mode: "unplanned")).to be_nil
      end

      it "does not return it while the primary is in service, or a server that is out of recovery without an upgrade" do
        postgres_server.strand.update(label: "wait")
        expect(failover_target(mode: "planned")).to be_nil

        postgres_server.strand.update(label: "wait_in_fence")
        resource.update(target_version: "16")
        upgraded.update(version: "16", physical_slot_ready_id: postgres_server.id)
        expect(answered_target("f,,,00000001\n")).to be_nil
      end
    end

    describe "for a read replica" do
      before { resource.update(parent_id: create_postgres_resource(project:, location_id: location.id).id, ha_type: PostgresResource::HaType::SYNC) }

      it "returns the replica with the highest lsn, also when it only follows the archive and has no slot" do
        add_standby("s1", "1/5,1/5", slot: false)
        ahead = add_standby("s2", ",1/10", slot: false)
        expect(failover_target.id).to eq(ahead.id)
        expect(failover_target(mode: "planned").id).to eq(ahead.id)
      end
    end
  end

  describe "#invalidated_logical_slots" do
    it "does not query versions before 17" do
      expect(postgres_server.vm.sshable).not_to receive(:_cmd)
      expect(postgres_server.invalidated_logical_slots).to eq({})
    end

    it "queries all permanent invalidated logical slots, including slots without failover enabled" do
      postgres_server.update(version: "17")
      expect(postgres_server.vm.sshable).to receive(:_cmd)
        .with("PGOPTIONS='-c statement_timeout=60s' psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SELECT slot_name, invalidation_reason FROM pg_replication_slots WHERE slot_type = 'logical' AND NOT temporary AND invalidation_reason IS NOT NULL ORDER BY slot_name")
        .and_return("slot1,wal_removed\nslot2,rows_removed\n")
      expect(postgres_server.invalidated_logical_slots).to eq({"slot1" => "wal_removed", "slot2" => "rows_removed"})
    end

    it "returns empty when there are no invalidated slots" do
      postgres_server.update(version: "18")
      expect(postgres_server.vm.sshable).to receive(:_cmd).and_return("")
      expect(postgres_server.invalidated_logical_slots).to eq({})
    end
  end

  describe "#unsynced_logical_failover_slots" do
    let(:standby) {
      described_class.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
    }
    let(:monitoring_psql_command) { "PGOPTIONS='-c statement_timeout=60s' psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'" }

    it "returns empty for read replicas" do
      expect(postgres_server).to receive(:read_replica?).and_return(true)
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns empty for versions below 17" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns empty when primary is fenced (avoids querying a stopped server)" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait_in_fence")
      expect(postgres_server.vm.sshable).not_to receive(:_cmd)
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns empty when primary has no logical failover slots" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("")
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns empty when all primary logical failover slots are synced and caught up on standby" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("slot1,0/100\nslot2,0/200")
      expect(standby.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("synced AND NOT temporary")).and_return("slot1,0/100\nslot2,0/200")
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns missing slot names when standby is missing a synced logical slot" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("slot1,0/100\nslot2,0/200")
      expect(standby.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("synced AND NOT temporary")).and_return("slot1,0/100")
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to eq(["slot2"])
    end

    it "returns slot names whose synced confirmed_flush lags the primary" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("slot1,0/200")
      expect(standby.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("synced AND NOT temporary")).and_return("slot1,0/100")
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to eq(["slot1"])
    end

    it "skips invalidated primary slots and logs them" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("slot1,0/100\nslot2,0/200,wal_removed\nslot3,0/300,rows_removed")
      expect(standby.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("synced AND NOT temporary")).and_return("slot1,0/100")
      expect(Clog).to receive(:emit).with("Skipping invalidated logical failover slots", {ubid: postgres_server.ubid, invalid_slots: ["slot2", "slot3"]}).and_call_original
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end

    it "returns empty without querying the standby when all primary slots are invalidated" do
      expect(postgres_server).to receive(:read_replica?).and_return(false)
      postgres_server.update(version: "17")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with(monitoring_psql_command, stdin: a_string_including("AND failover")).and_return("slot1,0/100,wal_removed")
      expect(standby.vm.sshable).not_to receive(:_cmd)
      expect(Clog).to receive(:emit).with("Skipping invalidated logical failover slots", {ubid: postgres_server.ubid, invalid_slots: ["slot1"]}).and_call_original
      expect(postgres_server.unsynced_logical_failover_slots(standby)).to be_empty
    end
  end

  describe "storage_size_gib" do
    it "returns the storage size in GiB" do
      VmStorageVolume.create(vm:, disk_index: 0, boot: false, size_gib: 64)
      expect(postgres_server.storage_size_gib).to eq(64)
    end

    it "returns zero if there is no storage volume" do
      expect(postgres_server.storage_size_gib).to be_zero
    end
  end

  describe "lsn_caught_up" do
    before do
      parent_resource = create_postgres_resource(project:, location_id: location.id)
      parent_vm = create_hosted_vm(project, private_subnet, "parent-vm")
      described_class.create(
        timeline:, resource: parent_resource, vm_id: parent_vm.id, is_representative: true,
        synchronization_status: "ready", timeline_access: "push", version: "16",
      )

      resource.update(parent: parent_resource)
      postgres_server.update(timeline_access: "fetch")
      allow(resource.parent.representative_server).to receive(:last_known_lsn).and_return("F/F")
    end

    it "returns true immediately for primary" do
      postgres_server.update(timeline_access: "push")
      expect(postgres_server.lsn_caught_up).to be(true)
    end

    it "returns true if the diff is under the catch up threshold" do
      expect(postgres_server).to receive(:last_known_lsn).and_return("F/F")
      expect(postgres_server.lsn_caught_up).to be_truthy
    end

    it "returns true if read replica and the parent representative server is nil" do
      postgres_server.resource.representative_server.update(is_representative: false)
      postgres_server.resource.update(restore_target: Time.now)
      expect(postgres_server.resource.representative_server).to receive(:last_known_lsn).and_return("F/F")
      expect(postgres_server).to receive(:last_known_lsn).and_return("F/F")
      expect(postgres_server.lsn_caught_up).to be_truthy
    end

    it "returns true if read replica and the parent is nil" do
      postgres_server.resource.update(parent_id: PostgresResource.generate_ubid.to_uuid)
      expect(postgres_server.read_replica?).to be(true)
      expect(postgres_server.lsn_caught_up).to be(true)
    end

    it "returns false if the diff is over the catch up threshold" do
      expect(postgres_server).to receive(:last_known_lsn).and_return("1/00000000")
      expect(postgres_server.lsn_caught_up).to be_falsey
    end

    it "returns true if the diff is under the catch up threshold for not read replica and uses the main representative server" do
      expect(postgres_server).to receive(:read_replica?).and_return(false).at_least(:once)
      resource.update(restore_target: Time.now)
      expect(postgres_server.resource.representative_server).to receive(:last_known_lsn).and_return("F/F")
      expect(postgres_server).to receive(:last_known_lsn).and_return("F/F")
      expect(postgres_server.lsn_caught_up).to be_truthy
    end

    it "returns false when the parent has no recorded lsn yet" do
      expect(resource.parent.representative_server).to receive(:last_known_lsn).and_return(nil)
      expect(postgres_server.lsn_caught_up).to be_falsey
    end

    it "returns false when self has no recorded lsn yet" do
      expect(postgres_server).to receive(:last_known_lsn).and_return(nil)
      expect(postgres_server.lsn_caught_up).to be_falsey
    end

    it "scales the threshold with the parent vm size" do
      parent_server = resource.parent.representative_server
      allow(parent_server).to receive(:last_known_lsn).and_return("1/40000000")
      expect(postgres_server).to receive(:last_known_lsn).and_return("1/2D000000").twice
      postgres_server.vm.update(vcpus: 16)
      parent_server.vm.update(vcpus: 4)
      expect(postgres_server.lsn_caught_up).to be(false)
      postgres_server.vm.update(vcpus: 2)
      parent_server.vm.update(vcpus: 8)
      expect(postgres_server.lsn_caught_up).to be(true)
    end
  end

  describe "#catch_up_lag_threshold" do
    it "is 64 MiB per parent vcpu clamped to 128 MiB and 1 GiB" do
      parent_server = instance_double(described_class, vm: instance_double(Vm))
      expect([1, 2, 8, 16, 64].map { |vcpus|
        allow(parent_server.vm).to receive(:vcpus).and_return(vcpus)
        postgres_server.catch_up_lag_threshold(parent_server) / 1024 / 1024
      }).to eq([128, 128, 512, 1024, 1024])
    end
  end

  describe "#last_known_lsn" do
    it "returns the value recorded by the monitor" do
      postgres_server.update_last_known_lsn("1/1234")
      expect(postgres_server.last_known_lsn).to eq("1/1234")
      postgres_server.lsn_monitor_ds.delete
    end

    it "returns nil when no pulse has been recorded" do
      expect(postgres_server.last_known_lsn).to be_nil
    end
  end

  describe "#current_lsn" do
    # Stub the ssh layer rather than run_query, which the cmd_exec linter forbids
    # stubbing; last_lsn_expression's branches are covered by their own examples.
    it "runs the recovery-aware lsn query on the server" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'", stdin: a_string_including("pg_is_in_recovery")).and_return("1/5\n")
      expect(postgres_server.current_lsn).to eq("1/5")
    end
  end

  describe "#data_disk_usage" do
    it "returns the used 1K blocks reported by df on /dat" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return("1024000\n")
      expect(postgres_server.data_disk_usage).to eq(1024000)
    end

    it "returns 0 when the ssh command fails" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_raise(RuntimeError)
      expect(postgres_server.data_disk_usage).to eq(0)
    end

    it "raises when the ssh command fails and raise_on_error is true" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_raise(RuntimeError, "boom")
      expect { postgres_server.data_disk_usage(raise_on_error: true) }.to raise_error(RuntimeError, "boom")
    end
  end

  describe "#disk_usage_percent" do
    it "returns the percentage reported by df on /dat" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  95%\n")
      expect(postgres_server.disk_usage_percent).to eq(95)
    end

    it "raises when the ssh command fails" do
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_raise(RuntimeError)
      expect { postgres_server.disk_usage_percent }.to raise_error(RuntimeError)
    end
  end

  it "initiates a new health monitor session" do
    forward = instance_double(Net::SSH::Service::Forward)
    expect(forward).to receive(:local_socket)
    session = Net::SSH::Connection::Session.allocate
    expect(session).to receive(:forward).and_return(forward)
    expect(postgres_server.vm.sshable).to receive(:start_fresh_session).and_return(session)
    postgres_server.init_health_monitor_session
    expect(File.stat(postgres_server.health_monitor_socket_path).mode & 0o777).to eq(0o700)
  end

  it "passes hardcoded port and database to Sequel.connect when opening a fresh db_connection" do
    db = instance_double(Sequel::Postgres::Database)
    expect(Sequel).to receive(:connect).with(
      hash_including(host: postgres_server.health_monitor_socket_path, port: 5432, database: "ubi_admin", user: "ubi_monitoring"),
    ).and_return(db)
    expect(db).to receive(:get).and_raise(Sequel::DatabaseConnectionError)

    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: nil}
    pulse = {reading: "down", reading_rpt: 1, reading_chg: Time.now}
    postgres_server.check_pulse(session:, previous_pulse: pulse)
  end

  it "initiates a new metrics export session" do
    session = Net::SSH::Connection::Session.allocate
    expect(postgres_server.vm.sshable).to receive(:start_fresh_session).and_return(session)
    postgres_server.init_metrics_export_session
  end

  it "checks pulse" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      db_connection: DB,
    }
    pulse = {
      reading: "down",
      reading_rpt: 5,
      reading_chg: Time.now - 30,
    }

    expect(postgres_server).not_to receive(:incr_checkup)

    postgres_server.check_pulse(session:, previous_pulse: pulse)
  end

  it "asks configure to heal when the denial crosses the detection threshold" do
    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: instance_double(Sequel::Postgres::Database)}
    pulse = {reading: "down", reading_rpt: 5, reading_chg: Time.now}
    Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError, 'FATAL:  permission denied for database "ubi_admin"')
    expect(Prog::PageNexus).not_to receive(:assemble)

    postgres_server.check_pulse(session:, previous_pulse: pulse)

    expect(Semaphore.where(strand_id: postgres_server.id, name: "configure").count).to eq(1)
  end

  it "neither heals nor pages for a standby, whose denial replicates from the primary" do
    postgres_server
    standby = described_class.create(timeline:, resource:, is_representative: false, synchronization_status: "ready", timeline_access: "fetch", version: "16")
    Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait")
    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: instance_double(Sequel::Postgres::Database)}
    pulse = {reading: "down", reading_rpt: 5, reading_chg: Time.now - 6 * 60}

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError, 'FATAL:  permission denied for database "ubi_admin"')
    expect(Prog::PageNexus).not_to receive(:assemble)

    standby.check_pulse(session:, previous_pulse: pulse)

    expect(Semaphore.where(name: "configure")).to be_empty
  end

  it "pages when the denial outlasts the heal window" do
    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: instance_double(Sequel::Postgres::Database)}
    pulse = {reading: "down", reading_rpt: 6, reading_chg: Time.now - 6 * 60}

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError, 'FATAL:  permission denied for database "ubi_admin"')

    postgres_server.check_pulse(session:, previous_pulse: pulse)

    page = Page.from_tag_parts("PGMonitoringAccessDenied", postgres_server.id)
    expect(page.summary).to eq("Postgres monitoring lost its database privileges")
    expect(page.severity).to eq("error")
    expect(page.details["related_resources"]).to eq([postgres_server.ubid])
    expect(page.resource_id).to eq(postgres_server.id)
    expect(page.resource_id).to eq(postgres_server.id)
  end

  it "waits for the heal window before paging" do
    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: instance_double(Sequel::Postgres::Database)}
    pulse = {reading: "down", reading_rpt: 6, reading_chg: Time.now}
    Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError, 'FATAL:  permission denied for database "ubi_admin"')
    expect(Prog::PageNexus).not_to receive(:assemble)

    postgres_server.check_pulse(session:, previous_pulse: pulse)

    expect(Semaphore.where(strand_id: postgres_server.id, name: "configure")).to be_empty
  end

  it "does not page when the pulse is down for an ordinary reason" do
    session = {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: instance_double(Sequel::Postgres::Database)}
    pulse = {reading: "down", reading_rpt: 5, reading_chg: Time.now}

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError, "could not connect to server")
    expect(Prog::PageNexus).not_to receive(:assemble)

    postgres_server.check_pulse(session:, previous_pulse: pulse)
  end

  it "resolves the privilege page once the pulse reads up again" do
    page = instance_double(Page)
    expect(Page).to receive(:from_tag_parts).with("PGMonitoringAccessDenied", postgres_server.id).and_return(page)
    expect(page).to receive(:incr_resolve)

    postgres_server.check_pulse(session: {db_connection: DB}, previous_pulse: {})
  end

  it "increments checkup semaphore if pulse is down for a while and the resource is not upgrading" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      db_connection: instance_double(Sequel::Postgres::Database),
    }
    pulse = {
      reading: "down",
      reading_rpt: 5,
      reading_chg: Time.now - 30,
    }

    expect(session[:db_connection]).to receive(:get).and_raise(Sequel::DatabaseConnectionError)
    expect(postgres_server).to receive(:reload).and_return(postgres_server)
    expect(postgres_server).to receive(:incr_checkup)
    Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
    postgres_server.check_pulse(session:, previous_pulse: pulse)
  end

  it "queries the recovery-aware lsn expression" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      db_connection: instance_double(Sequel::Postgres::Database),
    }
    pulse = {reading: "up", reading_rpt: 1, reading_chg: Time.now}

    expect(session[:db_connection]).to receive(:get).with(postgres_server.last_lsn_expression.as(:lsn)).and_return("1/5")
    expect(postgres_server.check_pulse(session:, previous_pulse: pulse)[:reading]).to eq("up")
  end

  # The not-in-recovery branch is pg_current_wal_lsn regardless of the cached
  # role, so a promoted server carrying a stale "standby" role uses its write
  # position, not a frozen pg_last_wal_receive_lsn.
  it "uses pg_last_wal_receive_lsn for a streaming standby" do
    expect(postgres_server).to receive(:standby?).and_return(true)
    Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")

    expect(DB.literal(postgres_server.last_lsn_expression)).to eq("(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_receive_lsn() ELSE pg_current_wal_lsn() END)")
  end

  it "uses pg_last_wal_replay_lsn for a read replica or pitr server" do
    # Read replicas and PITR are in recovery but not standby?, so they track
    # replayed WAL, not received.
    expect(postgres_server).to receive(:standby?).and_return(false)

    expect(DB.literal(postgres_server.last_lsn_expression)).to eq("(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END)")
  end

  it "uses pg_last_wal_replay_lsn while a standby is still catching up" do
    expect(postgres_server).to receive(:standby?).and_return(true)
    Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait_catch_up")

    expect(DB.literal(postgres_server.last_lsn_expression)).to eq("(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END)")
  end

  describe "lsn persistence during catch up" do
    let(:standby) {
      described_class.create(timeline:, resource:, is_representative: false, synchronization_status: "catching_up", timeline_access: "fetch", version: "16")
    }
    let(:session) { {db_connection: instance_double(Sequel::Postgres::Database)} }

    after { postgres_server.lsn_monitor_ds.delete }

    def pulse_twice
      expect(session[:db_connection]).to receive(:get).and_return("1/5", "1/6")
      pulse = postgres_server.check_pulse(session:, previous_pulse: {})
      expect(pulse[:reading_rpt]).to eq(1)
      expect(postgres_server.check_pulse(session:, previous_pulse: pulse)[:reading_rpt]).to eq(2)
    end

    it "persists every pulse while a standby of the resource is catching up" do
      Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait_catch_up")
      pulse_twice
      expect(session[:lsn_catch_up_in_progress]).to be(true)
      expect(postgres_server.last_known_lsn).to eq("1/6")
    end

    it "persists once a minute when no catch up is in progress" do
      Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait")
      pulse_twice
      expect(session[:lsn_catch_up_in_progress]).to be(false)
      expect(postgres_server.last_known_lsn).to eq("1/5")
    end

    it "persists every pulse of a primary that has a standby to fail over to, together with the time" do
      Strand.create_with_id(standby, prog: "Postgres::PostgresServerNexus", label: "wait")
      expect(postgres_server.lsn_bounds_failover_loss?).to be false
      resource.update(ha_type: PostgresResource::HaType::ASYNC)
      expect(standby.lsn_bounds_failover_loss?).to be false
      pulse_twice
      expect(postgres_server.last_known_lsn).to eq("1/6")
      expect(postgres_server.lsn_monitor_ds.get(:observed_at)).to be_within(60).of(Time.now)
    end

    it "does not count servers of unrelated resources" do
      other = described_class.create(timeline:, resource: create_postgres_resource(project:, location_id: location.id), is_representative: false, synchronization_status: "catching_up", timeline_access: "fetch", version: "16")
      Strand.create_with_id(other, prog: "Postgres::PostgresServerNexus", label: "wait_catch_up")
      expect(postgres_server.lsn_catch_up_in_progress?).to be(false)
    end
  end

  it "catches Sequel::Error if updating last known lsn fails" do
    expect(Clog).to receive(:emit).with("Failed to update last known lsn", instance_of(Hash)).and_call_original
    expect(postgres_server).to receive(:update_last_known_lsn).and_raise(Sequel::Error)
    postgres_server.check_pulse(session: {db_connection: DB}, previous_pulse: {})
  end

  it "runs query on vm" do
    expect(postgres_server.vm.sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SELECT 1").and_return("1\n")
    expect(postgres_server.run_query("SELECT 1")).to eq("1")
  end

  it "runs query with a custom statement timeout" do
    expect(postgres_server.vm.sshable).to receive(:_cmd).with("PGOPTIONS=-c\\ statement_timeout\\=5s psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SELECT 1").and_return("1\n")
    expect(postgres_server.run_query("SELECT 1", statement_timeout: 5)).to eq("1")
  end

  it "quotes a database name as a conninfo value, escaping backslashes and single quotes" do
    expect(described_class.conninfo("appdb")).to eq("dbname='appdb'")
    expect(described_class.conninfo("it's=a\\b")).to eq("dbname='it\\'s=a\\\\b'")
  end

  it "runs query over a provided ssh session" do
    session = Net::SSH::Connection::Session.allocate
    expect(postgres_server.vm.sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SELECT 1", session:).and_return("1\n")
    expect(postgres_server.run_query("SELECT 1", session:)).to eq("1")
  end

  it "returns the right storage_device_paths for AWS" do
    location.update(provider: "aws")
    expect(postgres_server.vm.sshable).to receive(:_cmd).with("lsblk -b -d -n -e 7 -o NAME,SIZE | sort -n -k2 | tail -n +2 | awk '{print \"/dev/\"$1}'").and_return("/dev/nvme1n1\n/dev/nvme2n1\n")
    expect(postgres_server.storage_device_paths).to eq(["/dev/nvme1n1", "/dev/nvme2n1"])
  end

  it "uses the default open_session_failure_page_threshold for AWS" do
    location.update(provider: "aws")
    expect(postgres_server.open_session_failure_page_threshold).to eq(MonitorableResource::OPEN_SESSION_FAILURE_PAGE_THRESHOLD)
  end

  it "returns the right storage_device_paths for Hetzner" do
    VmStorageVolume.create(vm:, disk_index: 0, boot: true, size_gib: 64)
    vsv = VmStorageVolume.create(vm:, disk_index: 1, boot: false, size_gib: 1024)
    expect(postgres_server.storage_device_paths).to eq([vsv.device_path])
  end

  it "#provider_dispatcher_group_name delegates to resource location, falling back to the vm's when the resource row is deleted" do
    expect(postgres_server.provider_dispatcher_group_name).to eq("metal")

    PostgresResource.dataset.where(id: resource.id).delete(force: true)
    postgres_server.refresh
    expect(postgres_server.provider_dispatcher_group_name).to eq("metal")
  end

  it "#aws? delegates to location" do
    expect(postgres_server.aws?).to be(false)
  end

  describe "#taking_over?" do
    it "returns true if the strand label is 'taking_over'" do
      expect(postgres_server).to receive(:strand).and_return(instance_double(Strand, label: "taking_over"))
      expect(postgres_server.taking_over?).to be true
    end

    it "returns true if the strand label is 'prepare_taking_over', which locks the server out before the promote" do
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "prepare_taking_over")
      expect(postgres_server.taking_over?).to be true
    end

    it "returns true if the strand label is 'backfill_wal_archive'" do
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "backfill_wal_archive")
      expect(postgres_server.taking_over?).to be true
    end

    it "returns false if the strand label is not 'wait'" do
      expect(postgres_server).to receive(:strand).and_return(instance_double(Strand, label: "wait"))
      expect(postgres_server.taking_over?).to be false
    end
  end

  describe "#switch_to_new_timeline" do
    it "switches to new timeline with current parent" do
      expect(Prog::Postgres::PostgresTimelineNexus).to receive(:assemble).and_return(instance_double(PostgresTimeline, id: "1ff21ff9-7534-4d28-820b-1da97199e39e"))
      expect(postgres_server).to receive(:update).with(timeline_id: "1ff21ff9-7534-4d28-820b-1da97199e39e", timeline_access: "push", synchronization_status: "ready")
      expect { postgres_server.switch_to_new_timeline }.not_to raise_error
    end

    it "switches to new timeline without current parent" do
      expect(Prog::Postgres::PostgresTimelineNexus).to receive(:assemble).and_return(instance_double(PostgresTimeline, id: "98637404-a37b-4991-a70f-1b7e3ffcbf31"))
      expect(postgres_server).to receive(:update).with(timeline_id: "98637404-a37b-4991-a70f-1b7e3ffcbf31", timeline_access: "push", synchronization_status: "ready")
      expect { postgres_server.switch_to_new_timeline(parent_id: nil) }.not_to raise_error
    end

    describe "backup schedule" do
      before { timeline.update(backup_window_start_at: 4, backup_retention_days: 14, backup_period_hours: 12) }

      it "is carried over to the new timeline with a parent" do
        postgres_server.switch_to_new_timeline(parent_id: timeline.id)
        expect(postgres_server.timeline).to have_attributes(backup_window_start_at: 4, backup_retention_days: 14, backup_period_hours: 12, parent_id: timeline.id)
      end

      it "is carried over to the new timeline without a parent" do
        postgres_server.switch_to_new_timeline(parent_id: nil)
        expect(postgres_server.timeline).to have_attributes(backup_window_start_at: 4, backup_retention_days: 14, backup_period_hours: 12, parent_id: nil)
      end
    end

    describe "backups from standby" do
      it "keeps the setting of the same database without a parent" do
        timeline.update(backup_from_standby: true)
        postgres_server.switch_to_new_timeline(parent_id: nil)
        expect(postgres_server.timeline.backup_from_standby).to be(true)
      end

      it "takes the project default for a new database with a parent" do
        timeline.update(backup_from_standby: true)
        postgres_server.switch_to_new_timeline
        expect(postgres_server.timeline.backup_from_standby).to be(false)

        postgres_server.resource.project.set_ff_postgres_backup_from_standby_default(true)
        postgres_server.reload.switch_to_new_timeline
        expect(postgres_server.timeline.backup_from_standby).to be(true)
      end
    end

    it "detaches the blob storage policy from the timeline it leaves behind" do
      previous_timeline = postgres_server.timeline
      expect(Prog::Postgres::PostgresTimelineNexus).to receive(:assemble).and_return(instance_double(PostgresTimeline, id: "98637404-a37b-4991-a70f-1b7e3ffcbf31"))
      expect(postgres_server).to receive(:update).with(timeline_id: "98637404-a37b-4991-a70f-1b7e3ffcbf31", timeline_access: "push", synchronization_status: "ready")
      expect(postgres_server).to receive(:detach_s3_policy).with(previous_timeline)

      expect { postgres_server.switch_to_new_timeline(parent_id: nil) }.not_to raise_error
    end

    it "configure new timeline on AWS" do
      location.update(provider: "aws")
      expect(Prog::Postgres::PostgresTimelineNexus).to receive(:assemble).and_return(instance_double(PostgresTimeline, id: "1ff21ff9-7534-4d28-820b-1da97199e39e"))
      expect(postgres_server).to receive(:update).with(timeline_id: "1ff21ff9-7534-4d28-820b-1da97199e39e", timeline_access: "push", synchronization_status: "ready")
      expect(postgres_server).to receive(:incr_configure_s3_new_timeline)
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo systemctl stop wal-g")
      expect(postgres_server).to receive(:refresh_walg_credentials)
      expect { postgres_server.switch_to_new_timeline }.not_to raise_error
    end
  end

  describe "#refresh_walg_credentials" do
    it "does nothing if timeline has no blob storage" do
      expect(postgres_server.timeline.blob_storage).to be_nil
      expect(vm.sshable).not_to receive(:_cmd)
      expect { postgres_server.refresh_walg_credentials }.not_to raise_error
    end

    it "refreshes walg credentials if timeline has blob storage not on aws" do
      expect(timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, root_certs: "root_certs")).at_least(:once)
      expect(timeline).to receive(:generate_walg_config).with(postgres_server.version, postgres_server).and_return("walg_config")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo -u postgres tee /etc/postgresql/wal-g.env > /dev/null", stdin: "walg_config")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo tee /usr/lib/ssl/certs/blob_storage_ca.crt > /dev/null", stdin: "root_certs")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo mkdir -p /etc/systemd/system/wal-g.service.d")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/wal-g.service.d/stop-timeout.conf > /dev/null", stdin: "[Service]\nTimeoutStopSec=5s\n")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo systemctl restart wal-g")
      expect { postgres_server.refresh_walg_credentials }.not_to raise_error
    end

    it "refreshes walg credentials if timeline has blob storage on aws" do
      location.update(provider: "aws")
      expect(timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, root_certs: "root_certs")).at_least(:once)
      expect(timeline).to receive(:generate_walg_config).with(postgres_server.version, postgres_server).and_return("walg_config")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo -u postgres tee /etc/postgresql/wal-g.env > /dev/null", stdin: "walg_config")
      expect(postgres_server.vm.sshable).not_to receive(:_cmd).with("sudo tee /usr/lib/ssl/certs/blob_storage_ca.crt > /dev/null", stdin: "root_certs")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo mkdir -p /etc/systemd/system/wal-g.service.d")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/wal-g.service.d/stop-timeout.conf > /dev/null", stdin: "[Service]\nTimeoutStopSec=5s\n")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo systemctl restart wal-g")
      expect { postgres_server.refresh_walg_credentials }.not_to raise_error
    end
  end

  describe "#walg_credentials_ready?" do
    it "returns true without ssh when timeline has no blob storage" do
      expect(postgres_server.timeline.blob_storage).to be_nil
      expect(postgres_server.vm.sshable).not_to receive(:_cmd)
      expect(postgres_server.walg_credentials_ready?).to be true
    end

    it "runs wal-g st check read and returns true on success" do
      expect(timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster))
      expect(postgres_server.vm.sshable).to receive(:_cmd).with("sudo -u postgres /usr/bin/wal-g st check read --config /etc/postgresql/wal-g.env")
      expect(postgres_server.walg_credentials_ready?).to be true
    end

    it "returns false when ssh check raises" do
      expect(timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster))
      expect(postgres_server.vm.sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("cmd", "", "denied", 1, nil))
      expect(postgres_server.walg_credentials_ready?).to be false
    end
  end

  describe "#install_rhizome" do
    it "has a shortcut to install Rhizome" do
      st = postgres_server.install_rhizome
      expect(st.prog).to eq("InstallRhizome")
      expect(st.stack).to eq(["subject_id" => postgres_server.vm.id, "target_folder" => "postgres"])
    end
  end

  describe "#export_metrics" do
    let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate} }
    let(:tsdb_client) { instance_double(VictoriaMetrics::Client) }

    it "calls observe_archival_backlog, observe_metrics_backlog, observe_data_disk_usage, and observe_root_disk_usage at export counts where count % 12 == 1" do
      session[:export_count] = 12
      allow(postgres_server).to receive(:scrape_endpoints).and_return([])
      expect(postgres_server).to receive(:observe_archival_backlog).with(session)
      expect(postgres_server).to receive(:observe_wal_archive).with(session)
      expect(postgres_server).to receive(:observe_metrics_backlog).with(session)
      expect(postgres_server).to receive(:observe_data_disk_usage).with(session)
      expect(postgres_server).to receive(:observe_root_disk_usage).with(session)
      expect(postgres_server).to receive(:observe_io_throttle).with(session)
      expect(postgres_server).to receive(:observe_replica_lag).with(session)

      postgres_server.export_metrics(session:, tsdb_client:)
    end

    it "observes before re-raising a failed export" do
      scrape = VictoriaMetrics::Client::Scrape.new(time: Time.now, samples: "metric 1")
      expect(postgres_server).to receive(:scrape_endpoints).with(session).and_return([scrape])
      expect(tsdb_client).to receive(:import_prometheus).with(scrape, postgres_server.metrics_config[:additional_labels]).and_raise(VictoriaMetrics::ClientError, "Broken pipe")
      expect(postgres_server).to receive(:observe_archival_backlog).with(session)
      expect(postgres_server).to receive(:observe_wal_archive).with(session)
      expect(postgres_server).to receive(:observe_metrics_backlog).with(session)
      expect(postgres_server).to receive(:observe_data_disk_usage).with(session)
      expect(postgres_server).to receive(:observe_root_disk_usage).with(session)
      expect(postgres_server).to receive(:observe_io_throttle).with(session)
      expect(postgres_server).to receive(:observe_replica_lag).with(session)

      expect { postgres_server.export_metrics(session:, tsdb_client:) }.to raise_error(VictoriaMetrics::ClientError, "Broken pipe")
      expect(session[:export_count]).to eq(1)
    end

    it "does not call observe methods when count % 12 != 1" do
      session[:export_count] = 2
      allow(postgres_server).to receive(:scrape_endpoints).and_return([])
      expect(postgres_server).not_to receive(:observe_archival_backlog)
      expect(postgres_server).not_to receive(:observe_wal_archive)
      expect(postgres_server).not_to receive(:observe_metrics_backlog)
      expect(postgres_server).not_to receive(:observe_data_disk_usage)
      expect(postgres_server).not_to receive(:observe_root_disk_usage)
      expect(postgres_server).not_to receive(:observe_io_throttle)
      expect(postgres_server).not_to receive(:observe_replica_lag)

      postgres_server.export_metrics(session:, tsdb_client:)
    end

    it "increments export_count in session" do
      allow(postgres_server).to receive(:observe_archival_backlog).with(session)
      allow(postgres_server).to receive(:observe_wal_archive).with(session)
      allow(postgres_server).to receive(:observe_metrics_backlog).with(session)
      allow(postgres_server).to receive(:observe_data_disk_usage).with(session)
      allow(postgres_server).to receive(:observe_root_disk_usage).with(session)
      allow(postgres_server).to receive(:observe_io_throttle).with(session)
      allow(postgres_server).to receive(:observe_replica_lag).with(session)
      allow(postgres_server).to receive(:scrape_endpoints).and_return([])

      expect(session[:export_count]).to be_nil
      postgres_server.export_metrics(session:, tsdb_client:)
      expect(session[:export_count]).to eq(1)

      postgres_server.export_metrics(session:, tsdb_client:)
      expect(session[:export_count]).to eq(2)
    end
  end

  describe "#observe_archival_backlog" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }

    before do
      allow(postgres_server).to receive(:archival_backlog_threshold).and_return(10)
    end

    it "checks archival backlog and does nothing if it is within limits" do
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000005.ready\n",
        "5\n",
      )

      postgres_server.observe_archival_backlog(session)

      expect(Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)).to be_nil
    end

    it "checks archival backlog and creates a page if it is outside of limits with no previous data" do
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000010.ready\n",
        "15\n",
      )

      postgres_server.observe_archival_backlog(session)

      page = Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)
      expect(page).not_to be_nil
      expect(page.summary).to eq("#{postgres_server.ubid} archival backlog high")
      expect(page.severity).to eq("warning")
      expect(page.details["archival_backlog"]).to eq(15)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "does not page when backlog is moderate and upload rate is above threshold" do
      # Previous: segment 5, now: segment 10 (5 segments = 80MB archived)
      # With 1 second elapsed, rate = 80 MB/s > 50 MB/s threshold
      session[:previous_oldest_pending_wal] = "000000010000000000000005.ready"
      session[:previous_archival_check_time] = Time.now - 1
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "00000001000000000000000A.ready\n",
        "15\n",
      )

      postgres_server.observe_archival_backlog(session)

      expect(Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)).to be_nil
    end

    it "pages when backlog is moderate but upload rate is below threshold" do
      # Previous: segment 5, now: segment 6 (1 segment = 16MB archived)
      # With 2 seconds elapsed, rate = 8 MB/s < 10 MB/s threshold
      session[:previous_oldest_pending_wal] = "000000010000000000000005.ready"
      session[:previous_archival_check_time] = Time.now - 2
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000006.ready\n",
        "15\n",
      )

      postgres_server.observe_archival_backlog(session)

      expect(Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)).not_to be_nil
    end

    it "pages when backlog is severe regardless of upload rate" do
      # Even with good upload rate, severe backlog (>2x threshold) should page
      session[:last_oldest_pending_wal] = "000000010000000000000010.ready"
      session[:last_archival_check_time] = Time.now - 1
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000020.ready\n",
        "25\n",
      )

      postgres_server.observe_archival_backlog(session)

      expect(Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)).not_to be_nil
    end

    it "checks archival backlog and resolves a page if it is back within limits" do
      Prog::PageNexus.assemble(
        "#{postgres_server.ubid} archival backlog high",
        ["PGArchivalBacklogHigh", postgres_server.id],
        postgres_server.ubid,
        resource_id: postgres_server.id,
        severity: "warning",
        extra_data: {archival_backlog: 30},
      )
      existing_page = Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000003.ready\n",
        "3\n",
      )

      postgres_server.observe_archival_backlog(session)
      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
    end

    it "does not resolve page when backlog is between 80% of threshold and threshold (hysteresis)" do
      # With threshold=10, page should only resolve when backlog < 8 (80% of 10)
      # Backlog of 9 should NOT trigger resolve
      Prog::PageNexus.assemble(
        "Archival backlog high",
        ["PGArchivalBacklogHigh", postgres_server.id],
        postgres_server.ubid,
        resource_id: postgres_server.id,
        severity: "warning",
        extra_data: {archival_backlog: 15},
      )
      existing_page = Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000009.ready\n",
        "9\n",
      )

      postgres_server.observe_archival_backlog(session)

      expect(existing_page.reload.semaphores.map(&:name)).not_to include("resolve")
    end

    it "logs errors when checking archival backlog fails" do
      allow(session[:ssh_session]).to receive(:_exec!).and_raise(Net::SSH::Exception.new("SSH error"))
      expect(Clog).to receive(:emit).with("Failed to observe archival backlog", instance_of(Hash)).and_call_original

      postgres_server.observe_archival_backlog(session)
    end

    it "sets oldest_pending to nil when no ready files exist" do
      # When find returns empty string (no .ready files), oldest_pending should be nil
      # This triggers the "no previous data" path in should_page_for_archival_backlog?
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "\n",
        "15\n",
      )
      postgres_server.observe_archival_backlog(session)

      page = Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)
      expect(page.summary).to eq("#{postgres_server.ubid} archival backlog high")
      expect(page.severity).to eq("warning")
      expect(page.details["archival_backlog"]).to eq(15)
      expect(page.details["disk_usage_percent"]).to eq(0)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "escalates severity to error when disk usage is high" do
      session[:disk_usage_percent] = 90
      allow(session[:ssh_session]).to receive(:_exec!).and_return(
        "000000010000000000000010.ready\n",
        "15\n",
      )

      postgres_server.observe_archival_backlog(session)

      page = Page.from_tag_parts("PGArchivalBacklogHigh", postgres_server.id)
      expect(page).not_to be_nil
      expect(page.severity).to eq("error")
      expect(page.details["disk_usage_percent"]).to eq(90)
    end
  end

  describe "#archival_backlog_threshold" do
    it "returns 1000 if the storage size is large" do
      allow(postgres_server).to receive(:storage_size_gib).and_return(1024)
      expect(postgres_server.archival_backlog_threshold).to eq(1000)
    end

    it "returns smaller threshold for smaller storage sizes" do
      allow(postgres_server).to receive(:storage_size_gib).and_return(100)
      expect(postgres_server.archival_backlog_threshold).to eq(320)
    end
  end

  describe "#should_page_for_archival_backlog?" do
    before do
      allow(postgres_server).to receive(:archival_backlog_threshold).and_return(10)
    end

    let(:now) { Time.now }
    let(:previous_time) { now - 1 }

    it "returns true when backlog is severe (more than 2x threshold)" do
      expect(postgres_server.should_page_for_archival_backlog?(
        25, "00000001000000000000000F.ready", "000000010000000000000005.ready", now, previous_time,
      )).to be true
    end

    it "returns true when there is no previous data" do
      expect(postgres_server.should_page_for_archival_backlog?(
        15, "00000001000000000000000F.ready", nil, now, nil,
      )).to be true
    end

    it "returns false when backlog is moderate and upload rate is above threshold" do
      # 5 segments = 80MB in 1 second = 80 MB/s > 50 MB/s
      expect(postgres_server.should_page_for_archival_backlog?(
        15, "00000001000000000000000A.ready", "000000010000000000000005.ready", now, previous_time,
      )).to be false
    end

    it "returns true when backlog is moderate but upload rate is below threshold" do
      # 1 segment = 16MB in 2 seconds = 8 MB/s < 10 MB/s
      expect(postgres_server.should_page_for_archival_backlog?(
        15, "000000010000000000000006.ready", "000000010000000000000005.ready", now, now - 2,
      )).to be true
    end

    it "returns true when backlog is moderate but upload rate cannot be calculated due to zero time elapsed" do
      expect(postgres_server.should_page_for_archival_backlog?(
        15, "000000010000000000000006.ready", "000000010000000000000005.ready", now, now,
      )).to be true
    end
  end

  describe "#wal2lsn" do
    it "converts WAL filename to LSN format" do
      # Segment 5 = 5 * 16MB = 83886080 = 0x5000000
      expect(postgres_server.wal2lsn("000000010000000000000005.ready")).to eq("00000000/5000000")
    end

    it "handles higher segment numbers" do
      # Segment 0x10 = 16 * 16MB = 268435456 = 0x10000000
      expect(postgres_server.wal2lsn("000000010000000000000010.ready")).to eq("00000000/10000000")
    end
  end

  describe "#observe_metrics_backlog" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }
    let(:now) { Time.now.utc.to_i }
    let(:reading) { ->(count, touched_secs_ago: 0, configured_secs_ago: 60 * 60) { "#{now} #{now - configured_secs_ago} #{now - touched_secs_ago} #{count}\n" } }

    before do
      allow(postgres_server).to receive(:metrics_config).and_return({
        metrics_dir: "/home/ubi/postgres/metrics",
        interval: "15s",
      })
    end

    it "checks metrics backlog and does nothing if it is within limits" do
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return(reading.call(10))

      postgres_server.observe_metrics_backlog(session)

      expect(Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)).to be_nil
    end

    it "checks metrics backlog and creates a page if it exceeds threshold" do
      # 30 files * 15 seconds = 450 > 300 threshold
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return(reading.call(30))

      postgres_server.observe_metrics_backlog(session)

      page = Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)
      expect(page).not_to be_nil
      expect(page.summary).to eq("#{postgres_server.ubid} metrics backlog high")
      expect(page.severity).to eq("warning")
      expect(page.details["metrics_backlog"]).to eq(30)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "checks metrics backlog and resolves a page if it is back within limits" do
      Prog::PageNexus.assemble(
        "Metrics backlog high",
        ["PGMetricsBacklogHigh", postgres_server.id],
        postgres_server.ubid,
        resource_id: postgres_server.id,
        severity: "warning",
        extra_data: {metrics_backlog: 30},
      )
      existing_page = Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)
      # 10 files * 15 seconds = 150 < 300 threshold
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return(reading.call(10))

      postgres_server.observe_metrics_backlog(session)

      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
    end

    it "pages when the metrics directory is missing" do
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return("#{now} #{now - 60 * 60} 0 0\n")

      postgres_server.observe_metrics_backlog(session)

      page = Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)
      expect(page.summary).to eq "#{postgres_server.ubid} is not collecting metrics"
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "pages when the directory has not been written to or drained recently" do
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return(reading.call(0, touched_secs_ago: 20 * 60))

      postgres_server.observe_metrics_backlog(session)

      page = Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)
      expect(page.summary).to eq "#{postgres_server.ubid} is not collecting metrics"
    end

    it "does not page a target whose metrics were only just configured" do
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return("#{now} #{now - 30} 0 0\n")

      postgres_server.observe_metrics_backlog(session)

      expect(Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)).to be_nil
    end

    it "does not resolve page if it is still high" do
      Prog::PageNexus.assemble(
        "Metrics backlog high",
        ["PGMetricsBacklogHigh", postgres_server.id],
        postgres_server.ubid,
        resource_id: postgres_server.id,
        severity: "warning",
        extra_data: {metrics_backlog: 30},
      )
      existing_page = Page.from_tag_parts("PGMetricsBacklogHigh", postgres_server.id)
      expect(session[:ssh_session]).to receive(:_exec!).with(
        "echo $(date +%s) $(stat -c %Y /home/ubi/postgres/metrics/config.json) $(test -d /home/ubi/postgres/metrics/done && stat -c %Y /home/ubi/postgres/metrics/done || echo 0) $(test -d /home/ubi/postgres/metrics/done && ls /home/ubi/postgres/metrics/done | wc -l || echo 0)",
      ).and_return(reading.call(19))

      postgres_server.observe_metrics_backlog(session)

      expect(existing_page.reload.semaphores.map(&:name)).not_to include("resolve")
    end
  end

  describe "#observe_replica_lag" do
    let(:session) { {} }
    # postgres_server (subject) is the representative primary of `resource`;
    # `standby` is a non-representative standby of the same resource. LSN values
    # below assume primary at "10/00000000": soft limit 1 GiB, hard limit 10 GiB.
    #   "10/00000000" => caught up         "F/80000000" =>  2 GiB behind (soft<lag<hard)
    #   "F/E0000000"  => 512 MiB behind    "D/00000000" => 12 GiB behind (>hard)
    let(:standby) {
      described_class.create(
        timeline:, resource:, vm_id: create_hosted_vm(project, private_subnet, "standby").id,
        is_representative: false, synchronization_status: "ready", timeline_access: "fetch", version: "16",
      ).tap { |s| Strand.create_with_id(s, prog: "Postgres::PostgresServerNexus", label: "wait") }
    }

    replica_lag_query = "SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn(), EXTRACT(EPOCH FROM (NOW() - pg_last_xact_replay_timestamp()))::int"

    def set_primary_lsn(lsn)
      DB[:postgres_lsn_monitor].insert(postgres_server_id: postgres_server.id, last_known_lsn: lsn)
    end

    it "does nothing for a primary" do
      expect(postgres_server).not_to receive(:_run_query)
      postgres_server.observe_replica_lag(session)
    end

    it "does nothing for a read replica whose parent is gone" do
      resource.update(parent_id: PostgresResource.generate_ubid.to_uuid)
      expect(standby).not_to receive(:_run_query)
      standby.observe_replica_lag(session)
    end

    it "does nothing while the replica is still catching up with its backup" do
      existing_page = Prog::PageNexus.assemble("#{standby.ubid} replica lag high", ["PGReplicaLagHigh", standby.id], standby.ubid, resource_id: standby.id, severity: "warning", extra_data: {byte_lag: 0, time_lag: 0, read_replica: false}).subject
      standby.strand.update(label: "wait_catch_up")
      session[:replica_lag_breach_count] = 4
      expect(standby).not_to receive(:_run_query)
      standby.observe_replica_lag(session)
      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
      expect(session[:replica_lag_breach_count]).to eq(0)
    end

    it "resolves an existing page after the replica is promoted to primary" do
      existing_page = Prog::PageNexus.assemble("#{standby.ubid} replica lag high", ["PGReplicaLagHigh", standby.id], standby.ubid, resource_id: standby.id, severity: "warning", extra_data: {byte_lag: 0, time_lag: 0, read_replica: false}).subject
      standby.update(timeline_access: "push")
      session[:replica_lag_breach_count] = 7
      expect(standby).not_to receive(:_run_query)
      standby.observe_replica_lag(session)
      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
      expect(session[:replica_lag_breach_count]).to eq(0)
    end

    it "resolves an existing page once the server leaves recovery, even while the row still says fetch" do
      set_primary_lsn("10/00000000")
      existing_page = Prog::PageNexus.assemble("#{standby.ubid} replica lag high", ["PGReplicaLagHigh", standby.id], standby.ubid, resource_id: standby.id, severity: "warning", extra_data: {byte_lag: 0, time_lag: 0, read_replica: false}).subject
      session[:replica_lag_breach_count] = 4
      session[:replica_lag_previous_replay_lsn] = "C/00000000"
      # 12 GiB behind, which would page, but the frozen replay lsn means nothing
      # on a server that has been promoted.
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("f,D/00000000,5")
      standby.observe_replica_lag(session)
      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
      expect(session[:replica_lag_breach_count]).to eq(0)
      expect(session).not_to have_key(:replica_lag_previous_replay_lsn)
    end

    it "does nothing when the primary has no recorded lsn yet" do
      postgres_server
      expect(standby).not_to receive(:_run_query)
      standby.observe_replica_lag(session)
    end

    it "does nothing when the replica replay lsn is empty" do
      set_primary_lsn("10/00000000")
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,,100")
      standby.observe_replica_lag(session)
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).to be_nil
    end

    it "treats a caught-up replica as zero lag even when the replay timestamp is old" do
      set_primary_lsn("10/00000000")
      # Replay caught up to the primary, but replay_age is huge (idle primary).
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,10/00000000,100000")
      session[:replica_lag_breach_count] = 4
      standby.observe_replica_lag(session)
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).to be_nil
      expect(session[:replica_lag_breach_count]).to eq(0)
    end

    [96, 8192].each do |byte_lag|
      it "ignores an old replay timestamp with a stable #{byte_lag}-byte WAL gap" do
        set_primary_lsn("10/#{byte_lag.to_s(16)}")
        expect(standby.vm.sshable).to receive(:_cmd).with(
          "PGOPTIONS=-c\\ statement_timeout\\=5s psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'", stdin: replica_lag_query,
        ).exactly(5).times.and_return("t,10/00000000,100000")

        5.times { standby.observe_replica_lag(session) }

        expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).to be_nil
        expect(session[:replica_lag_breach_count]).to eq(0)
      end
    end

    it "resolves an existing page when only a small WAL tail remains" do
      set_primary_lsn("10/00000060")
      existing_page = Prog::PageNexus.assemble("#{standby.ubid} replica lag high", ["PGReplicaLagHigh", standby.id], standby.ubid, resource_id: standby.id, severity: "warning", extra_data: {byte_lag: 96, time_lag: 100000, read_replica: false}).subject
      session[:replica_lag_breach_count] = 5
      expect(standby.vm.sshable).to receive(:_cmd).with(
        "PGOPTIONS=-c\\ statement_timeout\\=5s psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'", stdin: replica_lag_query,
      ).and_return("t,10/00000000,100000")

      standby.observe_replica_lag(session)

      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
      expect(session[:replica_lag_breach_count]).to eq(0)
    end

    it "pages after five time breaches when the WAL gap exceeds one page" do
      set_primary_lsn("10/00002001")
      expect(standby.vm.sshable).to receive(:_cmd).with(
        "PGOPTIONS=-c\\ statement_timeout\\=5s psql -U ubi_monitoring -d ubi_admin -t --csv -v 'ON_ERROR_STOP=1'", stdin: replica_lag_query,
      ).exactly(5).times.and_return("t,10/00000000,1000")

      4.times { standby.observe_replica_lag(session) }
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).to be_nil

      standby.observe_replica_lag(session)

      page = Page.from_tag_parts("PGReplicaLagHigh", standby.id)
      expect(page.details["byte_lag"]).to eq(8193)
      expect(page.details["time_lag"]).to eq(1000)
      expect(page.severity).to eq("warning")
    end

    it "does not page while the replica is past the soft limit but still making progress" do
      set_primary_lsn("10/00000000")
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return(
        "t,F/80000000,5", "t,F/88000000,5", "t,F/90000000,5", "t,F/98000000,5", "t,F/A0000000,5",
      )
      5.times { standby.observe_replica_lag(session) }
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).to be_nil
      expect(session[:replica_lag_breach_count]).to be_nil
    end

    it "pages when the replica is past the soft limit and stalled for the 5th consecutive check" do
      set_primary_lsn("10/00000000")
      session[:replica_lag_breach_count] = 3
      session[:replica_lag_previous_replay_lsn] = "F/80000000"
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,F/80000000,5", "t,F/80000000,5") # same lsn as previous => no progress
      2.times { standby.observe_replica_lag(session) }
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id).resource_id).to eq(standby.id)
    end

    it "pages past the hard limit even while the replica is making progress" do
      set_primary_lsn("10/00000000")
      session[:replica_lag_breach_count] = 4
      session[:replica_lag_previous_replay_lsn] = "C/00000000"
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,D/00000000,5") # 12 GiB behind, but progressed from C/0
      standby.observe_replica_lag(session)
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).not_to be_nil
    end

    it "pages on time lag even when byte lag is below the soft limit" do
      set_primary_lsn("10/00000000")
      session[:replica_lag_breach_count] = 4
      session[:replica_lag_previous_replay_lsn] = "F/E0000000"
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,F/E0000000,1000") # 512 MiB behind, replay 1000s old
      standby.observe_replica_lag(session)
      expect(Page.from_tag_parts("PGReplicaLagHigh", standby.id)).not_to be_nil
    end

    it "resolves an existing page once lag recovers" do
      set_primary_lsn("10/00000000")
      existing_page = Prog::PageNexus.assemble("#{standby.ubid} replica lag high", ["PGReplicaLagHigh", standby.id], standby.ubid, resource_id: standby.id, severity: "warning", extra_data: {byte_lag: 0, time_lag: 0, read_replica: false}).subject
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,10/00000000,5") # caught up
      standby.observe_replica_lag(session)
      expect(existing_page.reload.semaphores.map(&:name)).to include("resolve")
    end

    it "logs and does not raise when the replica query fails" do
      set_primary_lsn("10/00000000")
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_raise("boom")
      expect(Clog).to receive(:emit).with("Failed to observe replica lag", instance_of(Hash)).and_call_original
      expect { standby.observe_replica_lag(session) }.not_to raise_error
    end

    it "for read replicas it uses the parent's primary lsn" do
      parent_resource = create_postgres_resource(project:, location_id: location.id)
      parent_primary = described_class.create(
        timeline:, resource: parent_resource, vm_id: create_hosted_vm(project, private_subnet, "parent-vm").id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16",
      )
      resource.update(parent: parent_resource)
      postgres_server.update(timeline_access: "fetch")
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
      DB[:postgres_lsn_monitor].insert(postgres_server_id: parent_primary.id, last_known_lsn: "10/00000000")

      expect(postgres_server.read_replica?).to be(true)
      session[:replica_lag_breach_count] = 4
      session[:replica_lag_previous_replay_lsn] = "C/00000000"
      expect(postgres_server).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,D/00000000,5") # 12 GiB behind > hard
      postgres_server.observe_replica_lag(session)
      page = Page.from_tag_parts("PGReplicaLagHigh", postgres_server.id)
      expect(page).not_to be_nil
      expect(page.details["read_replica"]).to be(true)
    end

    it "looks for a page only once per session while the server is not a lag subject" do
      postgres_server.observe_replica_lag(session)
      page = Prog::PageNexus.assemble("#{postgres_server.ubid} replica lag high", ["PGReplicaLagHigh", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning", extra_data: {byte_lag: 0, time_lag: 0, read_replica: false}).subject
      postgres_server.observe_replica_lag(session)
      expect(page.reload.semaphores.map(&:name)).not_to include("resolve")
    end

    it "looks for a page again after it has paged in the same session" do
      set_primary_lsn("10/00000000")
      standby.update(timeline_access: "push")
      standby.observe_replica_lag(session)

      standby.update(timeline_access: "fetch")
      session[:replica_lag_breach_count] = 4
      session[:replica_lag_previous_replay_lsn] = "C/00000000"
      expect(standby).to receive(:_run_query).with(replica_lag_query, user: "ubi_monitoring", dbname: "ubi_admin", statement_timeout: 5).and_return("t,D/00000000,5")
      standby.observe_replica_lag(session)
      page = Page.from_tag_parts("PGReplicaLagHigh", standby.id)
      expect(page).not_to be_nil

      standby.update(timeline_access: "push")
      standby.observe_replica_lag(session)
      expect(page.reload.semaphores.map(&:name)).to include("resolve")
    end
  end

  describe "#observe_data_disk_usage" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }

    it "increments check_disk_usage on the resource when primary and usage >= 77%" do
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  80%\n")
      postgres_server.observe_data_disk_usage(session)
      expect(Semaphore.where(strand_id: resource.strand.id, name: "check_disk_usage").count).to eq(1)
    end

    it "does nothing when primary and usage < 77% and no prior auto-scale action" do
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  50%\n")
      expect(resource).not_to receive(:incr_check_disk_usage)
      postgres_server.observe_data_disk_usage(session)
    end

    it "increments check_disk_usage when primary and usage < 77% but storage_auto_scale_action_performed_80 is set" do
      resource.incr_storage_auto_scale_action_performed_80
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  50%\n")
      postgres_server.observe_data_disk_usage(session)
      expect(Semaphore.where(strand_id: resource.strand.id, name: "check_disk_usage").count).to eq(1)
    end

    it "does not duplicate check_disk_usage semaphore when already set on primary" do
      resource.incr_check_disk_usage
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  80%\n")
      postgres_server.observe_data_disk_usage(session)
      expect(Semaphore.where(strand_id: resource.strand.id, name: "check_disk_usage").count).to eq(1)
    end

    it "creates a page for non-primary server with usage >= 95%" do
      postgres_server.update(is_representative: false, timeline_access: "fetch")
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  96%\n")
      postgres_server.observe_data_disk_usage(session)

      page = Page.from_tag_parts("PGDiskUsageHigh", postgres_server.id)
      expect(page.summary).to eq("High disk usage on non-primary PG server (96%)")
      expect(page.severity).to eq("warning")
      expect(page.details["disk_usage_percent"]).to eq(96)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "resolves PGDiskUsageHigh page for non-primary server with usage < 95%" do
      postgres_server.update(is_representative: false, timeline_access: "fetch")
      page = Prog::PageNexus.assemble("High disk usage on non-primary PG server", ["PGDiskUsageHigh", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning")
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")
      postgres_server.observe_data_disk_usage(session)
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "does nothing for non-primary server with usage < 95% and no existing page" do
      postgres_server.update(is_representative: false, timeline_access: "fetch")
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")
      expect(Prog::PageNexus).not_to receive(:assemble)
      expect(resource).not_to receive(:incr_check_disk_usage)
      postgres_server.observe_data_disk_usage(session)
    end

    it "logs errors when checking data disk usage fails" do
      expect(session[:ssh_session]).to receive(:_exec!).and_raise(Net::SSH::Exception.new("SSH error"))
      expect(Clog).to receive(:emit).with("Failed to observe data disk usage", instance_of(Hash)).and_call_original
      postgres_server.observe_data_disk_usage(session)
    end
  end

  describe "disk usage monitor persistence" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }

    it "observe_data_disk_usage upserts the observed percent with a timestamp" do
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  42%\n")
      postgres_server.observe_data_disk_usage(session)
      row = postgres_server.disk_usage_monitor_ds.first
      expect(row[:data_disk_usage_percent]).to eq(42)
      expect(row[:observed_at]).not_to be_nil

      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent /dat | tail -n 1").and_return("  43%\n")
      postgres_server.observe_data_disk_usage(session)
      expect(postgres_server.disk_usage_monitor_ds.count).to eq(1)
      expect(postgres_server.disk_usage_monitor_ds.get(:data_disk_usage_percent)).to eq(43)
    end

    it "observed_disk_usage_percent returns fresh observations and nil for stale or missing ones" do
      expect(postgres_server.observed_disk_usage_percent).to be_nil

      DB[:postgres_disk_usage_monitor].insert(postgres_server_id: postgres_server.id, data_disk_usage_percent: 42, observed_at: Time.now - PostgresServer::DISK_USAGE_MAX_AGE_SECONDS - 60)
      expect(postgres_server.observed_disk_usage_percent).to be_nil

      postgres_server.disk_usage_monitor_ds.update(observed_at: Time.now)
      expect(postgres_server.observed_disk_usage_percent).to eq(42)
    end

    it "deletes the monitor row on destroy" do
      DB[:postgres_disk_usage_monitor].insert(postgres_server_id: postgres_server.id, data_disk_usage_percent: 42, observed_at: Time.now)
      postgres_server.destroy
      expect(DB[:postgres_disk_usage_monitor].where(postgres_server_id: postgres_server.id).count).to eq(0)
    end
  end

  describe "#observe_root_disk_usage" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }

    it "creates an error page for primary server with usage >= 95%" do
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent / | tail -n 1").and_return("  96%\n")
      postgres_server.observe_root_disk_usage(session)

      page = Page.from_tag_parts("PGRootDiskUsageHigh", postgres_server.id)
      expect(page.summary).to eq("High root disk usage on PG server (96%)")
      expect(page.severity).to eq("error")
      expect(page.details["root_disk_usage_percent"]).to eq(96)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "creates a warning page for non-primary server with usage >= 95%" do
      postgres_server.update(is_representative: false, timeline_access: "fetch")
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent / | tail -n 1").and_return("  96%\n")
      postgres_server.observe_root_disk_usage(session)

      page = Page.from_tag_parts("PGRootDiskUsageHigh", postgres_server.id)
      expect(page.summary).to eq("High root disk usage on PG server (96%)")
      expect(page.severity).to eq("warning")
      expect(page.details["root_disk_usage_percent"]).to eq(96)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "resolves PGRootDiskUsageHigh page when usage < 95%" do
      page = Prog::PageNexus.assemble("High root disk usage on PG server", ["PGRootDiskUsageHigh", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "error")
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent / | tail -n 1").and_return("  85%\n")
      postgres_server.observe_root_disk_usage(session)
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "does nothing when usage < 95% and no existing page" do
      expect(session[:ssh_session]).to receive(:_exec!).with("df --output=pcent / | tail -n 1").and_return("  85%\n")
      expect(Prog::PageNexus).not_to receive(:assemble)
      postgres_server.observe_root_disk_usage(session)
    end

    it "logs errors when checking root disk usage fails" do
      expect(session[:ssh_session]).to receive(:_exec!).and_raise(Net::SSH::Exception.new("SSH error"))
      expect(Clog).to receive(:emit).with("Failed to observe root disk usage", instance_of(Hash)).and_call_original
      postgres_server.observe_root_disk_usage(session)
    end
  end

  describe "#observe_wal_archive" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }
    let(:command) { "sudo find /dat/16/data/pg_wal/archive_status -name '*.ready' -printf '%T@\\n' | sort -n | head -n 1; date +%s" }
    let(:archived_until) { timeline.wal_archive_monitor_ds.get(:archived_until) }

    before do
      MinioCluster.create(project_id: Config.postgres_service_project_id, location_id: timeline.location_id, name: "pgminio", admin_user: "root", admin_password: "root")
    end

    it "records the time of the VM if no segment waits for the archiver" do
      vm_now = Time.now.to_i - 30
      expect(session[:ssh_session]).to receive(:_exec!).with(command).and_return("#{vm_now}\n")
      postgres_server.observe_wal_archive(session)
      expect(archived_until).to eq(Time.at(vm_now))
    end

    it "records when the oldest waiting segment was completed, whatever the VM takes for now" do
      ready_at = Time.at(Time.now.to_i - 3600, 228972, :usec)
      expect(session[:ssh_session]).to receive(:_exec!).with(command).and_return("#{ready_at.to_i}.2289721030\n#{ready_at.to_i + 7200}\n")
      postgres_server.observe_wal_archive(session)
      expect(archived_until).to be_within(0.001).of(ready_at)
    end

    it "does not record a time in the future if the clock of the VM is ahead" do
      expect(session[:ssh_session]).to receive(:_exec!).with(command).and_return("#{Time.now.to_i + 3600}\n")
      postgres_server.observe_wal_archive(session)
      expect(archived_until).to be_within(5).of(Time.now)
    end

    it "records nothing if the segments cannot be listed" do
      expect(session[:ssh_session]).to receive(:_exec!).with(command).and_return("find: Permission denied\n4600\n")
      expect(Clog).to receive(:emit).with("Failed to observe WAL archive", hash_including(postgres_server_id: postgres_server.id))
      postgres_server.observe_wal_archive(session)
      expect(archived_until).to be_nil
    end

    it "does nothing on a server that does not archive" do
      expect(session[:ssh_session]).not_to receive(:_exec!)
      postgres_server.update(timeline_access: "fetch")
      postgres_server.observe_wal_archive(session)

      postgres_server.update(timeline_access: "push")
      MinioCluster.dataset.destroy
      postgres_server.observe_wal_archive(session)
      expect(archived_until).to be_nil
    end
  end

  describe "#observe_io_throttle" do
    let(:session) {
      {ssh_session: Net::SSH::Connection::Session.allocate}
    }
    let(:io_throttle_cmd) { "stat -c '%Y' /sys/fs/cgroup/system.slice/system-postgresql.slice/postgresql@16-main.service/throttled/io.max 2>/dev/null || echo missing; date +%s" }
    let(:vm_now) { Time.now.to_i }

    it "does nothing when io.max file is missing" do
      expect(session[:ssh_session]).to receive(:_exec!).with(io_throttle_cmd).and_return("missing\n#{vm_now}\n")
      expect(Prog::PageNexus).not_to receive(:assemble)
      postgres_server.observe_io_throttle(session)
    end

    it "creates a stale page when io.max mtime is older than 120 seconds" do
      old_mtime = vm_now - 121
      expect(session[:ssh_session]).to receive(:_exec!).with(io_throttle_cmd).and_return("#{old_mtime}\n#{vm_now}\n")
      postgres_server.observe_io_throttle(session)

      page = Page.from_tag_parts("PGIOThrottleStale", postgres_server.id)
      expect(page.summary).to eq("#{postgres_server.ubid} I/O throttle stale")
      expect(page.severity).to eq("warning")
      expect(page.details["io_max_mtime"]).to eq(Time.at(old_mtime).to_s)
      expect(page.details["related_resources"]).to eq([postgres_server.ubid])
      expect(page.resource_id).to eq(postgres_server.id)
    end

    it "resolves stale page and logs when io.max mtime is recent" do
      recent_mtime = vm_now - 10
      expect(session[:ssh_session]).to receive(:_exec!).with(io_throttle_cmd).and_return("#{recent_mtime}\n#{vm_now}\n")
      page = Prog::PageNexus.assemble("#{postgres_server.ubid} I/O throttle stale",
        ["PGIOThrottleStale", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id, severity: "warning")
      postgres_server.observe_io_throttle(session)
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "does not fail resolving stale page when no existing page" do
      recent_mtime = vm_now - 10
      expect(session[:ssh_session]).to receive(:_exec!).with(io_throttle_cmd).and_return("#{recent_mtime}\n#{vm_now}\n")
      expect(Prog::PageNexus).not_to receive(:assemble)
      postgres_server.observe_io_throttle(session)
    end
  end

  if Config.unfrozen_test?
    describe "#attach_s3_policy_if_needed" do
      it "calls attach_role_policy when needs s3 policy attachment" do
        location.update(provider: "aws")
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        AwsInstance.create_with_id(vm, iam_role: "role")
        iam_client = Aws::IAM::Client.new(stub_responses: true)
        LocationCredentialAws.create(location:, assume_role: "role")

        expect(postgres_server.timeline.location.location_credential_aws).to receive(:aws_iam_account_id).and_return("aws-account-id").at_least(:once)
        expect(postgres_server.timeline.location.location_credential_aws).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn: postgres_server.timeline.aws_s3_policy_arn)
        postgres_server.attach_s3_policy_if_needed
      end

      it "detaches parent timeline when Config.aws_postgres_iam_access set" do
        location.update(provider: "aws")
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        AwsInstance.create_with_id(vm, iam_role: "role")
        iam_client = Aws::IAM::Client.new(stub_responses: true)
        LocationCredentialAws.create(location:, assume_role: "role")

        parent = create_postgres_timeline(location_id: location.id)
        timeline.update(parent:)
        expect(postgres_server.timeline.location.location_credential_aws).to receive(:aws_iam_account_id).and_return("aws-account-id").at_least(:once)
        expect(postgres_server.timeline.location.location_credential_aws).to receive(:iam_client).and_return(iam_client)
        expect(postgres_server.timeline.parent.location.location_credential_aws).to receive(:aws_iam_account_id).and_return("aws-account-id").at_least(:once)
        expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn: postgres_server.timeline.aws_s3_policy_arn)
        expect(iam_client).to receive(:detach_role_policy).with(role_name: "role", policy_arn: postgres_server.timeline.parent.aws_s3_policy_arn)
        postgres_server.attach_s3_policy_if_needed
      end

      it "does not detach parent timeline when Config.aws_postgres_iam_access not set" do
        location.update(provider: "aws")
        AwsInstance.create_with_id(vm, iam_role: "role")
        LocationCredentialAws.create(location:, assume_role: "role")

        expect(postgres_server.vm.aws_instance).not_to receive(:iam_role)
        postgres_server.attach_s3_policy_if_needed
      end

      it "does not call attach_role_policy when needs s3 policy attachment" do
        LocationCredentialAws.create(location:, assume_role: "role")
        expect(postgres_server.timeline.location.location_credential_aws).not_to receive(:aws_iam_account_id)
        postgres_server.attach_s3_policy_if_needed
      end
    end
  end

  describe "#run_query" do
    it "raises if given interpolated string" do
      string = "string"
      expect { postgres_server.run_query("interpolated #{string}") }.to raise_error(NetSsh::PotentialInsecurity)
    end
  end

  describe "#display_state" do
    before do
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait")
    end

    it "returns running for wait label" do
      expect(postgres_server.display_state).to eq("running")
    end

    it "returns unavailable for unavailable label" do
      postgres_server.strand.update(label: "unavailable")
      expect(postgres_server.display_state).to eq("unavailable")
    end

    it "returns failing_over for failover labels" do
      postgres_server.strand.update(label: "taking_over")
      expect(postgres_server.display_state).to eq("failing_over")
    end

    it "returns restarting while a restart is pending" do
      postgres_server.strand.update(label: "wait")
      postgres_server.incr_restart
      expect(postgres_server.display_state).to eq("restarting")
    end

    it "returns synchronizing for wait_catch_up label" do
      postgres_server.strand.update(label: "wait_catch_up")
      expect(postgres_server.display_state).to eq("synchronizing")
    end

    it "returns synchronizing for wait_synchronization label" do
      postgres_server.strand.update(label: "wait_synchronization")
      expect(postgres_server.display_state).to eq("synchronizing")
    end

    it "returns deleting for destroy label" do
      postgres_server.strand.update(label: "destroy")
      expect(postgres_server.display_state).to eq("deleting")
    end

    it "returns creating when initial_provisioning semaphore is set" do
      postgres_server.strand.update(label: "mount_data_disk")
      postgres_server.incr_initial_provisioning
      expect(postgres_server.display_state).to eq("creating")
    end

    it "returns updating for configure label" do
      postgres_server.strand.update(label: "configure")
      expect(postgres_server.display_state).to eq("updating")
    end

    it "returns updating for refresh_certificates label" do
      postgres_server.strand.update(label: "refresh_certificates")
      expect(postgres_server.display_state).to eq("updating")
    end
  end

  describe "#metrics_config" do
    it "labels the exported metrics with the location and tags" do
      resource.update(tags: [{"key" => "env", "value" => "prod"}])

      expect(postgres_server.metrics_config[:additional_labels]).to eq({"pg_tags_label_env" => "prod"}.merge(
        location_id: location.ubid,
        location_name: "us-west-2",
        location_provider: "ubicloud",
        location_display_name: "us-west-2",
      ))
    end
  end

  describe "#logs_config" do
    it "returns config with resource_name, resource_id, instance, server_role, version, and empty destinations" do
      config = postgres_server.logs_config
      expect(config[:instance]).to eq(postgres_server.ubid)
      expect(config[:resource_name]).to eq(resource.name)
      expect(config[:resource_id]).to eq(resource.ubid)
      expect(config[:server_role]).to eq("primary")
      expect(config[:version]).to eq("16")
      expect(config[:log_destinations]).to eq([])
    end

    it "returns standby as server_role for standby servers" do
      allow(postgres_server).to receive(:primary?).and_return(false)
      expect(postgres_server.logs_config[:server_role]).to eq("standby")
    end

    it "ships no auth logs to CloudWatch outside AWS" do
      expect(postgres_server.logs_config[:cloudwatch_auth_region]).to be_nil
    end

    it "installs no GuardDuty agent outside AWS" do
      expect(postgres_server.logs_config[:guardduty_region]).to be_nil
    end

    context "with an AWS location" do
      let(:location) {
        Location.create(
          name: "us-west-2",
          project:,
          display_name: "aws-us-west-2",
          ui_name: "aws-us-west-2",
          provider: "aws",
          visible: true,
        )
      }

      it "ships auth logs to the CloudWatch region for a project with the feature flag" do
        project.set_ff_aws_cloudwatch_logs(true)
        expect(postgres_server.logs_config[:cloudwatch_auth_region]).to eq("us-west-2")
      end

      it "ships no auth logs to CloudWatch for a project without the feature flag" do
        expect(postgres_server.logs_config[:cloudwatch_auth_region]).to be_nil
      end

      it "installs the GuardDuty agent from the server's region for a project with the feature flag" do
        project.set_ff_aws_cloudwatch_logs(true)
        expect(postgres_server.logs_config[:guardduty_region]).to eq("us-west-2")
      end

      it "installs no GuardDuty agent for a project without the feature flag" do
        expect(postgres_server.logs_config[:guardduty_region]).to be_nil
      end
    end

    it "includes log destinations" do
      PostgresLogDestination.create(
        postgres_resource_id: resource.id,
        name: "graylog",
        type: "syslog",
        url: "tcp://logs.example.com:6514",
      )
      destinations = postgres_server.logs_config[:log_destinations]
      expect(destinations.length).to eq(1)
      expect(destinations.first).to eq({type: "syslog", url: "tcp://logs.example.com:6514", options: nil})
    end

    it "emits no managed parseable destination when no ParseableResource exists" do
      expect(postgres_server.logs_config[:log_destinations]).to eq([])
    end

    context "with a managed Parseable service" do
      let(:parseable_project) { Project.create(name: "parseable-svc") }
      let(:parseable_resource) {
        ParseableResource.create(
          location_id: location.id,
          name: "test-parseable",
          admin_user: "admin",
          admin_password: "dummy-password",
          root_cert_1: "root_cert_1",
          root_cert_key_1: "root_cert_key_1",
          root_cert_2: "root_cert_2",
          root_cert_key_2: "root_cert_key_2",
          blob_storage_access_key: "access-key",
          blob_storage_secret_key: "secret-key",
          target_vm_size: "standard-2",
          target_storage_size_gib: 100,
          project_id: parseable_project.id,
        )
      }

      before do
        allow(Config).to receive_messages(
          postgres_service_project_id: parseable_project.id,
          parseable_host_name: "parseable.example.com",
          parseable_endpoint_override: nil,
        )
        parseable_resource
      end

      it "emits no managed parseable destination when no server exists" do
        expect(postgres_server.logs_config[:log_destinations]).to eq([])
      end

      it "emits no managed parseable destination when log aggregation setup hasn't completed yet" do
        ParseableServer.create(parseable_resource_id: parseable_resource.id, vm_id: vm.id)
        expect(resource.parseable_password).to be_nil

        expect(postgres_server.logs_config[:log_destinations]).to eq([])
      end

      it "emits a managed parseable destination with auth, CA bundle, and JSON encoding when credentials are set" do
        ps = ParseableServer.create(parseable_resource_id: parseable_resource.id, vm_id: vm.id)
        resource.update(parseable_password: "scoped-pw")

        destinations = postgres_server.logs_config[:log_destinations]
        expect(destinations.length).to eq(1)
        managed = destinations.first
        expect(managed[:type]).to eq("otlp")
        expect(managed[:url]).to eq(ps.endpoint)
        expect(managed[:options]["encoding"]).to eq("json")
        expect(managed[:options]["ca_bundle"]).to eq(parseable_resource.root_certs)
        expected_auth = "Basic " + Base64.strict_encode64("#{resource.ubid}:scoped-pw")
        expect(managed[:options]["headers"]).to include(
          "X-P-Stream" => resource.ubid,
          "X-P-Log-Source" => "otel-logs",
          "Authorization" => expected_auth,
        )
      end

      it "places the managed parseable destination before user-configured destinations" do
        ParseableServer.create(parseable_resource_id: parseable_resource.id, vm_id: vm.id)
        resource.update(parseable_password: "scoped-pw")
        PostgresLogDestination.create(
          postgres_resource_id: resource.id,
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        )

        destinations = postgres_server.logs_config[:log_destinations]
        expect(destinations.map { |d| d[:type] }).to eq(["otlp", "syslog"])
      end

      it "emits no managed parseable destination when no ParseableResource exists for the postgres server location" do
        other_location = Location.create(name: "eu-west-1", display_name: "eu-west-1", ui_name: "eu-west-1", visible: false, provider: "hetzner")
        other_resource = create_postgres_resource(project:, location_id: other_location.id)
        other_server = described_class.create(
          timeline: create_postgres_timeline(location_id: other_location.id),
          resource: other_resource, vm_id: vm.id, is_representative: true,
          synchronization_status: "ready", timeline_access: "push", version: "16",
        )
        expect(other_server.logs_config[:log_destinations]).to eq([])
      end

      it "uses endpoint override without auth or CA bundle when parseable_endpoint_override is set" do
        expect(Config).to receive_messages(
          parseable_endpoint_override: "https://parseable-dev.example.com:8000",
        )
        destinations = postgres_server.logs_config[:log_destinations]
        expect(destinations.length).to eq(1)
        managed = destinations.first
        expect(managed[:url]).to eq("https://parseable-dev.example.com:8000")
        expect(managed[:options]["headers"]).not_to have_key("Authorization")
        expect(managed[:options]).not_to have_key("ca_bundle")
      end
    end
  end
end

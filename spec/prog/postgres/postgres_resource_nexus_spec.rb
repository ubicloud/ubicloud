# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresResourceNexus do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource) }
  let(:st) { postgres_resource.strand }
  let(:postgres_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  let(:private_subnet) {
    PrivateSubnet.create(
      name: "pg-subnet", project:, location_id:,
      net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
    )
  }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
  end

  describe ".assemble" do
    def placed_az_suffix(postgres_resource)
      nic = postgres_resource.representative_server.vm.user_nic
      AwsSubnet[nic.strand.stack[0]["aws_subnet_id"]].az_suffix
    end

    let(:customer_project) { Project.create(name: "default") }
    let(:private_location) {
      loc = Location.create(
        name: "us-west-2",
        display_name: "aws-us-west-2",
        ui_name: "aws-us-west-2",
        visible: true,
        provider: "aws",
        project: postgres_project,
      )
      LocationCredentialAws.create(
        access_key: "access-key-id",
        secret_key: "secret-access-key",
      ) { it.id = loc.id }
      LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
      loc
    }

    it "validates input" do
      expect {
        described_class.assemble(project_id: "pjtyk9ryq65t1j01jpv00m03eb", location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128)
      }.to raise_error RuntimeError, "No existing project"

      expect {
        described_class.assemble(project_id: customer_project.id, location_id: nil, name: "pg/server/name", target_vm_size: "standard-2", target_storage_size_gib: 128)
      }.to raise_error RuntimeError, "No existing location"

      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128)
      }.not_to raise_error

      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: "pgd2m9djgryj6nq73jrdddnkrt")
      }.to raise_error RuntimeError, "No existing parent"

      private_location.update(project: customer_project)
      described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 118)

      expect {
        parent = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-parent-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: parent.id, restore_target: Time.now)
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: restore_target"
    end

    it "does not allow giving different version than parent for restore" do
      parent = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-parent-name", target_vm_size: "standard-2", target_storage_size_gib: 128, target_version: "16").subject
      restore_target = Time.now
      parent.timeline.update(cached_earliest_backup_at: restore_target - 15 * 60)
      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: parent.id, target_version: "17", restore_target:)
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: version"
    end

    it "passes timeline of parent resource if parent is passed" do
      parent = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      restore_target = Time.now
      parent.timeline.update(cached_earliest_backup_at: restore_target - 15 * 60)

      child_strand = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name-2", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: parent.id, restore_target:)
      child = child_strand.subject
      expect(child.representative_server.timeline_id).to eq(parent.timeline.id)
      expect(child.representative_server.timeline_access).to eq("fetch")
    end

    it "enables backups from standby on the new timeline per the project default" do
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-standby-off", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      expect(pg.timeline.backup_from_standby).to be(false)

      customer_project.set_ff_postgres_backup_from_standby_default(true)
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-standby-on", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      expect(pg.timeline.backup_from_standby).to be(true)
    end

    it "defaults target_image_family to ubuntu-2604 for a top-level resource" do
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-fam-default", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      expect(pg.target_image_family).to eq("ubuntu-2604")
    end

    it "threads an explicit target_image_family onto a top-level resource" do
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-fam-explicit", target_vm_size: "standard-2", target_storage_size_gib: 128, target_image_family: "ubuntu-2604").subject
      expect(pg.target_image_family).to eq("ubuntu-2604")
    end

    it "inherits the parent's serving image family for a child resource" do
      parent = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-parent-fam", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      parent.representative_server.update(image_family: "ubuntu-2604")
      restore_target = Time.now
      parent.timeline.update(cached_earliest_backup_at: restore_target - 15 * 60)

      child = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-child-fam", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: parent.id, restore_target:).subject
      expect(child.target_image_family).to eq("ubuntu-2604")
    end

    it "uses existing orphaned timeline when restore_from_timeline_id is set" do
      existing = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-existing", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      timeline = existing.representative_server.timeline
      restore_target = Time.now
      timeline.update(cached_earliest_backup_at: restore_target - 15 * 60)

      restored = described_class.assemble(
        project_id: customer_project.id, location_id:, name: "pg-restored", target_vm_size: "standard-2", target_storage_size_gib: 128,
        restore_from_timeline_id: timeline.id, restore_target:,
      ).subject

      expect(restored.representative_server.timeline_id).to eq(timeline.id)
      expect(restored.representative_server.timeline_access).to eq("fetch")
      expect(restored.parent_id).to be_nil
      expect(restored.superuser_password).not_to eq(existing.superuser_password)
    end

    it "supports PITR via restore_from_timeline_id after the original resource is deleted" do
      original = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-deleted", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      timeline = original.representative_server.timeline
      restore_target = Time.now
      timeline.update(cached_earliest_backup_at: restore_target - 15 * 60)
      original.representative_server.destroy
      original.destroy

      restored = described_class.assemble(
        project_id: customer_project.id, location_id:, name: "pg-pitr", target_vm_size: "standard-2", target_storage_size_gib: 128,
        restore_from_timeline_id: timeline.id, restore_target:,
      ).subject

      expect(restored.representative_server.timeline_id).to eq(timeline.id)
      expect(restored.restore_target).to be_within(1).of(restore_target)
    end

    it "rejects restore_from_timeline_id with parent_id" do
      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128,
          parent_id: "pgd2m9djgryj6nq73jrdddnkrt", restore_from_timeline_id: "pt00000000000000000000000a")
      }.to raise_error RuntimeError, "Cannot specify both parent_id and restore_from_timeline_id"
    end

    it "rejects restore_from_timeline_id referencing a missing timeline" do
      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128,
          restore_from_timeline_id: "00000000-0000-0000-0000-000000000001", restore_target: Time.now)
      }.to raise_error RuntimeError, "No existing timeline"
    end

    it "rejects a restore_target outside of the restore window" do
      timeline = create_postgres_timeline(location_id:)
      timeline.update(cached_earliest_backup_at: Time.now - 24 * 60 * 60)
      expect { described_class.validate_restore_target(Time.now - 25 * 60 * 60, timeline) }.to raise_error(Validation::ValidationFailed) { |ex| expect(ex.details[:restore_target]).to start_with("Restore target must be between ") }
    end

    it "rejects a restore_target that the WAL archive has not reached" do
      parent = create_postgres_resource(project: customer_project, location_id:)
      timeline = create_postgres_server(resource: parent).timeline
      timeline.update(cached_earliest_backup_at: Time.now - 24 * 60 * 60)
      archived_until = Time.now - 60 * 60
      timeline.update_archived_until(archived_until)
      restore = ->(restore_target) {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-restored", target_vm_size: "standard-2", target_storage_size_gib: 128, parent_id: parent.id, restore_target:)
      }

      expect { restore.call(archived_until) }.to raise_error(Validation::ValidationFailed) { |ex| expect(ex.details[:restore_target]).to start_with("Restore target must be between ") }
      expect(restore.call(archived_until - 2 * 60).subject.restore_target).to be_within(1).of(archived_until - 2 * 60)
    end

    it "accepts the earliest restore time as it is displayed" do
      parent = create_postgres_resource(project: customer_project, location_id:)
      timeline = create_postgres_server(resource: parent).timeline
      timeline.update(cached_earliest_backup_at: Time.at(Time.now.to_i - 24 * 60 * 60, 700, :millisecond))

      displayed = timeline.earliest_restore_time.utc.iso8601
      expect(described_class.validate_restore_target(displayed, timeline)).to eq(Time.new(displayed))
    end

    it "says that no backup is known if there is no restore window" do
      timeline = create_postgres_timeline(location_id:)
      expect { described_class.validate_restore_target(Time.now, timeline) }.to raise_error(Validation::ValidationFailed) { |ex| expect(ex.details).to eq({restore_target: "No restorable backup is known at the moment"}) }
    end

    it "validates restore_target against the orphaned timeline's window" do
      existing = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-existing", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      timeline = existing.representative_server.timeline

      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-restored", target_vm_size: "standard-2", target_storage_size_gib: 128,
          restore_from_timeline_id: timeline.id, restore_target: Time.now)
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: restore_target"
    end

    it "places the first server in the zone the requested id names" do
      private_location.update(project: customer_project)
      LocationAz.create(location_id: private_location.id, az: "b", zone_id: "usw2-az2")

      pg = described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-preferred",
        target_vm_size: "standard-2", target_storage_size_gib: 128, preferred_availability_zone_id: "usw2-az2").subject
      expect(placed_az_suffix(pg)).to eq("b")
      expect(pg.representative_server.vm.strand.stack[0]["required_availability_zone"]).to be_nil

      pg = described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-required",
        target_vm_size: "standard-2", target_storage_size_gib: 128, required_availability_zone_id: "usw2-az2").subject
      expect(placed_az_suffix(pg)).to eq("b")
      expect(pg.representative_server.vm.strand.stack[0]["required_availability_zone"]).to eq("b")
    end

    it "refuses to create a resource requiring a zone id the location does not have" do
      private_location.update(project: customer_project)

      expect {
        described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-name",
          target_vm_size: "standard-2", target_storage_size_gib: 128, required_availability_zone_id: "usw2-az9")
      }.to raise_error RuntimeError, "us-west-2 has no availability zone usw2-az9"
      expect(PostgresResource.where(name: "pg-name")).to be_empty
    end

    it "rejects a resource that both prefers and requires an availability zone" do
      private_location.update(project: customer_project)

      expect {
        described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-name",
          target_vm_size: "standard-2", target_storage_size_gib: 128, preferred_availability_zone_id: "usw2-az1", required_availability_zone_id: "usw2-az2")
      }.to raise_error Sequel::ValidationFailed, "preferred_availability_zone_id and required_availability_zone_id is invalid"
    end

    it "rejects an availability zone request for a location without availability zones" do
      expect {
        described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2",
          target_storage_size_gib: 128, required_availability_zone_id: "usw2-az1")
      }.to raise_error RuntimeError, "Availability zone requests are only supported for AWS locations"
      expect(PostgresResource.where(name: "pg-name")).to be_empty
    end

    it "creates internal firewall and customer private subnet and firewall" do
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      private_subnet = pg.private_subnet
      expect(private_subnet.project_id).to eq customer_project.id

      customer_firewall = pg.customer_firewall
      expect(pg.private_subnet.firewalls).to eq [customer_firewall]
      expect(customer_firewall.project_id).to eq customer_project.id
      expect(customer_firewall.firewall_rules.map { "#{it.cidr}:#{it.port_range.to_range}" }.sort).to eq [
        "0.0.0.0/0:5432...5433",
        "0.0.0.0/0:6432...6433",
        "::/0:5432...5433",
        "::/0:6432...6433",
      ]

      internal_firewall = pg.internal_firewall
      expect(internal_firewall.project_id).to eq postgres_project.id
      expect(internal_firewall.firewall_rules.map { "#{it.cidr}:#{it.port_range.to_range}" }.sort).to eq [
        "0.0.0.0/0:22...23",
        "#{private_subnet.net4}:5432...5433",
        "#{private_subnet.net4}:6432...6433",
        "::/0:22...23",
        "#{private_subnet.net6}:5432...5433",
        "#{private_subnet.net6}:6432...6433",
      ]
    end

    it "uses Config.control_plane_outbound_cidrs to limit SSH access" do
      expect(Config).to receive(:control_plane_outbound_cidrs).and_return(["1.2.3.4/32"]).at_least(:once)
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      internal_firewall = pg.internal_firewall
      expect(internal_firewall.firewall_rules.map { "#{it.cidr}:#{it.port_range.to_range}" }.sort).to eq [
        "1.2.3.4/32:22...23",
        "#{pg.private_subnet.net4}:5432...5433",
        "#{pg.private_subnet.net4}:6432...6433",
        "#{pg.private_subnet.net6}:5432...5433",
        "#{pg.private_subnet.net6}:6432...6433",
      ]
    end

    it "gives a new dual-NIC GCP resource a management NIC and no SSH rule in the internal firewall" do
      allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["1.2.3.4/32"])
      gcp_location = Location[name: "gcp-us-central1"]
      mgmt_subnet = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, project_id: postgres_project.id,
        location_id: gcp_location.id, net4: "100.64.0.0/20", net6: "fd1b:9793:dcef:cd0e::/64")
      Strand.create_with_id(mgmt_subnet, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
      customer_project.set_ff_postgres_gcp_dual_nic(true)

      pg = described_class.assemble(project_id: customer_project.id, location_id: gcp_location.id, name: "pg-name",
        target_vm_size: "c4a-standard-lssd-4", target_storage_size_gib: 375).subject

      expect(pg.representative_server.vm.management_nic.private_subnet_id).to eq(mgmt_subnet.id)
      expect(pg.internal_firewall.firewall_rules.map { it.port_range.to_range }).not_to include(22...23)
    end

    it "applies Config.postgres_internal_firewall_cidrs to the internal firewall" do
      expect(Config).to receive(:postgres_internal_firewall_cidrs).and_return(["3.143.188.173/32", "18.224.223.229/32"]).at_least(:once)
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      rules = pg.internal_firewall.firewall_rules.map { "#{it.cidr}:#{it.port_range.to_range}" }
      expect(rules).to include(
        "3.143.188.173/32:5432...5433",
        "3.143.188.173/32:6432...6433",
        "18.224.223.229/32:5432...5433",
        "18.224.223.229/32:6432...6433",
      )
    end

    it "uses presigned cert if available for hostname version v3" do
      DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
      allow(Config).to receive_messages(acme_email: "test@ubicloud.com")
      st = Strand.create_with_id(Prog::Vnet::MaintainPresignedPostgresCerts::STRAND_ID, prog: "Vnet::MaintainPresignedPostgresCerts", label: "wait", schedule: Time.now - 100)
      postgres_resource_id = PostgresResource.generate_uuid
      cert_data, csr_key = Util.create_certificate(subject: "/CN=*.#{UBID.to_ubid(postgres_resource_id)}.pg.ubicloud.app", duration: 60 * 60 * 24 * 30 * 3)
      cert_data = cert_data.to_s
      csr_key = csr_key.to_der
      cert = Cert.create(hostname: "*.#{UBID.to_ubid(postgres_resource_id)}.pg.ubicloud.app", cert: cert_data, csr_key:)
      DB[:presigned_postgres_cert].insert(postgres_resource_id:, cert_id: cert.id)
      expect(PostgresResource.count).to eq 0
      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, hostname_version: "v3").subject
      expect(PostgresResource.count).to eq 1
      expect(pg.id).to eq postgres_resource_id
      expect(pg.project_id).to eq customer_project.id
      expect(pg.hostname).to eq "pg-name.#{UBID.to_ubid(postgres_resource_id)}.pg.ubicloud.app"
      expect(pg.hostname_version).to eq "v3"
      expect(pg.server_cert).to eq cert_data
      expect(pg.server_cert_key).to eq OpenSSL::PKey::EC.new(csr_key).to_pem
      expect(pg.strand.stack[0]["use_publicly_signed_certificates"]).to be true
      expect(pg.strand.stack[0]["current_cert_id"]).to eq cert.id
      expect(DB[:presigned_postgres_cert].count).to eq 0
      expect(st.reload.schedule).to be_within(5).of(Time.now)
    end

    it "handles case where presigned cert isn't available for hostname version v3" do
      DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
      allow(Config).to receive_messages(postgres_service_hostname: "pg.ubicloud.app", acme_email: "test@ubicloud.com")
      expect(PostgresResource.count).to eq 0
      st = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, hostname_version: "v3")
      pg = st.subject
      expect(PostgresResource.count).to eq 1
      expect(pg.project_id).to eq customer_project.id
      expect(pg.hostname).to eq "pg-name.#{pg.ubid}.pg.ubicloud.app"
      expect(pg.hostname_version).to eq "v3"
      expect(pg.server_cert).to be_nil
      expect(pg.server_cert_key).to be_nil
      expect(pg.strand.stack[0]["use_publicly_signed_certificates"]).to be true
      expect(pg.strand.stack[0]["initial_cert_id"]).to eq pg.strand.stack[0]["current_cert_id"]
      cert = Cert.with_pk!(pg.strand.stack[0]["initial_cert_id"])
      expect(pg.strand.stack[0]["current_cert_id"]).to eq cert.id
      expect(cert.hostname).to eq "*.#{pg.ubid}.pg.ubicloud.app"
      expect(cert.private_hostname).to eq "*.#{pg.ubid}.private.pg.ubicloud.app"
      expect(cert.strand.label).to eq "start"
      expect(cert.strand.stack[0]["waiting_strand_id"]).to eq pg.id
      expect(cert.strand.stack[0]["remaining_auto_restarts"]).to eq 100
      expect(cert.strand.stack[0]["wakeup_semaphore"]).to be_nil
    end

    it "does not use publicly signed certs for hostname version v3 if there is no DNS zone" do
      allow(Config).to receive_messages(postgres_service_hostname: "pg.ubicloud.app", acme_email: "test@ubicloud.com")
      expect(PostgresResource.count).to eq 0
      st = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128, hostname_version: "v3")
      pg = st.subject
      expect(PostgresResource.count).to eq 1
      expect(pg.project_id).to eq customer_project.id
      expect(pg.hostname).to be_nil
      expect(pg.hostname_version).to eq "v3"
      expect(pg.server_cert).to be_nil
      expect(pg.server_cert_key).to be_nil
      expect(pg.strand.stack[0]).not_to have_key("use_publicly_signed_certificates")
      expect(pg.strand.stack[0]).not_to have_key("initial_cert_id")
      expect(pg.strand.stack[0]).not_to have_key("current_cert_id")
    end

    it "sets use_different_az semaphore for AWS locations when FF is set" do
      customer_project.set_ff_postgres_aws_use_different_azs_for_standbys(true)
      private_location.update(project: customer_project)

      pg = described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      expect(pg.use_different_az_set?).to be true
    end

    it "does not set use_different_az for non-AWS locations when FF is set" do
      customer_project.set_ff_postgres_aws_use_different_azs_for_standbys(true)

      pg = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      expect(pg.use_different_az_set?).to be false
    end

    it "does not set use_different_az when FF is not set" do
      private_location.update(project: customer_project)

      pg = described_class.assemble(project_id: customer_project.id, location_id: private_location.id, name: "pg-name", target_vm_size: "standard-2", target_storage_size_gib: 128).subject

      expect(pg.use_different_az_set?).to be false
    end
  end

  describe ".unarchive" do
    let(:customer_project) { Project.create(name: "default") }

    it "rejects malformed UBIDs" do
      expect { described_class.unarchive("u" * 26) }.to raise_error(RuntimeError, /Invalid UBID/)
    end

    it "fails if archived PostgresResource not found" do
      id = "00000000-0000-0000-0000-000000000001"
      expect { described_class.unarchive(id) }.to raise_error(RuntimeError, "No archived PostgresResource for id #{id}")
    end

    it "fails if archived representative server not found" do
      pg = create_postgres_resource(project: customer_project, location_id:)
      id = pg.id
      pg.destroy
      expect { described_class.unarchive(id) }.to raise_error(RuntimeError, "No archived representative PostgresServer for id #{id}")
    end

    it "fails if original timeline no longer exists" do
      pg = create_postgres_resource(project: customer_project, location_id:)
      server = create_postgres_server(resource: pg)
      timeline = server.timeline
      id = pg.id
      pg.destroy
      server.destroy
      timeline.destroy
      expect { described_class.unarchive(id) }.to raise_error(RuntimeError, /Original timeline .* no longer exists/)
    end

    it "fails if original timeline has no restorable backup" do
      pg = create_postgres_resource(project: customer_project, location_id:)
      server = create_postgres_server(resource: pg)
      id = pg.id
      pg.destroy
      server.destroy
      expect { described_class.unarchive(id) }.to raise_error(RuntimeError, /has no restorable backup/)
    end

    it "reports the listing error instead of a missing backup if backups cannot be listed" do
      pg = create_postgres_resource(project: customer_project, location_id:)
      server = create_postgres_server(resource: pg)
      id = pg.id
      pg.destroy
      server.destroy
      MinioCluster.create(project_id: postgres_project.id, location_id:, name: "minio", admin_user: "admin", admin_password: "pw", root_cert_1: "ca")
      expect(Minio::Client).to receive(:new).and_return(client = instance_double(Minio::Client))
      expect(client).to receive(:list_objects).and_raise(RuntimeError.new("Connection refused")).twice
      expect { described_class.unarchive(id) }.to raise_error(RuntimeError, "Connection refused")
    end

    it "accepts a UBID and resolves to UUID" do
      pg = create_postgres_resource(project: customer_project, location_id:)
      ubid = pg.ubid
      id = pg.id
      pg.destroy
      expect { described_class.unarchive(ubid) }.to raise_error(RuntimeError, "No archived representative PostgresServer for id #{id}")
    end

    it "reassembles archived resource fetching from original timeline" do
      original = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-archived", target_vm_size: "standard-2", target_storage_size_gib: 128, hostname_version: "v1").subject
      timeline = original.representative_server.timeline
      timeline.update(cached_earliest_backup_at: Time.now - 30 * 60)
      # Representative served ubuntu-2604 (so the backup carries its index bytes),
      # but the resource target drifted to ubuntu-2204. The unarchive must follow
      # the representative's serving family, not the drifted target.
      original.representative_server.update(image_family: "ubuntu-2604")
      original.update(maintenance_window_start_at: 5, cert_auth_users: ["alice"], trusted_ca_certs: "ca-pem", target_image_family: "ubuntu-2204")
      id = original.id
      original.representative_server.destroy
      original.destroy

      strand = described_class.unarchive(id)
      restored = strand.subject

      expect(restored.name).to eq("pg-archived")
      expect(restored.project_id).to eq(customer_project.id)
      expect(restored.id).not_to eq(id)
      expect(restored.restore_target).to be_nil
      expect(restored.maintenance_window_start_at).to eq(5)
      expect(restored.cert_auth_users).to eq(["alice"])
      expect(restored.trusted_ca_certs).to eq("ca-pem")
      expect(restored.hostname_version).to eq("v1")
      expect(restored.target_image_family).to eq("ubuntu-2604")
      expect(restored.representative_server.timeline_id).to eq(timeline.id)
      expect(restored.representative_server.timeline_access).to eq("fetch")
      expect(restored.representative_server.unarchive_set?).to be true
      expect(restored.representative_server.update_superuser_password_set?).to be true
      # archived firewall rules are not restored, assemble's defaults remain
      expect(restored.customer_firewall.firewall_rules.count).to eq(4)
    end

    it "leaves the customer firewall without rules when asked to" do
      original = described_class.assemble(project_id: customer_project.id, location_id:, name: "pg-archived", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      original.representative_server.timeline.update(cached_earliest_backup_at: Time.now - 30 * 60)
      id = original.id
      original.representative_server.destroy
      original.destroy

      restored = described_class.unarchive(id, with_firewall_rules: false).subject

      expect(restored.customer_firewall.firewall_rules).to be_empty
      expect(restored.internal_firewall.firewall_rules).not_to be_empty
    end
  end

  describe "#before_run" do
    it "hops to destroy and stops billing records when needed" do
      postgres_server
      # Use a past start time so that finalize results in a non-empty span
      # (within a transaction, now() returns the same time, so span would be empty otherwise)
      past_span = Sequel.pg_range((Time.now - 3600)..)
      br1 = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: BillingRate.from_resource_properties("PostgresVCpu", "standard-standard", "hetzner-fsn1", false)["id"],
        amount: 2,
        span: past_span,
      )
      br2 = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: BillingRate.from_resource_properties("PostgresStorage", "standard", "hetzner-fsn1", false)["id"],
        amount: 64,
        span: past_span,
      )
      fresh_nx = described_class.new(st)
      fresh_nx.incr_destroy
      expect { fresh_nx.before_run }.to hop("destroy")
      expect(br1.reload.span.end).not_to be_nil
      expect(br2.reload.span.end).not_to be_nil
    end

    it "does not hop to destroy if already in the destroy state" do
      postgres_server
      nx.incr_destroy
      st.update(label: "destroy")
      expect { nx.before_run }.not_to hop("destroy")
    end

    it "does not hop to destroy if already in the archive_remaining_wal state" do
      postgres_server
      nx.incr_destroy
      st.update(label: "archive_remaining_wal")
      expect { nx.before_run }.not_to hop("destroy")
    end

    it "does not hop to destroy if already in the wait_children_destroyed state" do
      postgres_server
      nx.incr_destroy
      st.update(label: "wait_children_destroyed")
      expect { nx.before_run }.not_to hop("destroy")
    end

    it "pops if in trigger_pg_current_xact_id_on_parent state and has a parent" do
      postgres_server
      nx.incr_destroy
      st.update(label: "trigger_pg_current_xact_id_on_parent")
      expect { nx.before_run }.to exit({"msg" => "exiting early due to destroy semaphore"})
    end
  end

  describe "#start" do
    it "starts an independent strand for log aggregation setup and hops" do
      postgres_server
      expect { nx.start }.to hop("wait_representative_server")

      strand = Strand.first(prog: "Postgres::SetupLogAggregation")
      expect(strand.label).to eq("start")
      expect(strand.parent_id).to be_nil
      expect(strand.stack[0]["subject_id"]).to eq(postgres_resource.id)
    end
  end

  describe "#wait_representative_server" do
    it "naps if postgres server is not ready" do
      postgres_server
      expect { nx.wait_representative_server }.to nap(60)
    end

    it "hops if postgres server is ready" do
      postgres_server.vm.update(provisioned_at: Time.now)
      expect { nx.wait_representative_server }.to hop("refresh_dns_record")
      expect(Semaphore.where(strand_id: st.id, name: "initial_provisioning").first).to exist
    end

    it "buds trigger_pg_current_xact_id_on_parent if it has parent" do
      postgres_server.vm.update(provisioned_at: Time.now)
      parent = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource: parent)
      postgres_resource.update(parent:)
      expect { nx.wait_representative_server }.to hop("refresh_dns_record")
      expect(st.children.count).to eq(1)
      expect(st.children.first.label).to eq("trigger_pg_current_xact_id_on_parent")
    end
  end

  describe "#trigger_pg_current_xact_id_on_parent" do
    it "triggers pg_current_xact_id and pops" do
      postgres_server
      parent = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource: parent)
      postgres_resource.update(parent:)

      fresh_nx = described_class.new(st)
      parent_sshable = fresh_nx.postgres_resource.parent.representative_server.vm.sshable
      expect(parent_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", hash_including(:stdin)).and_return("1234")

      expect { fresh_nx.trigger_pg_current_xact_id_on_parent }.to exit({"msg" => "triggered pg_current_xact_id"})
    end

    describe "when the primary of the parent does not answer" do
      let(:parent) { create_postgres_resource(project:, location_id:).tap { create_postgres_server(resource: it) } }
      let(:fresh_nx) { described_class.new(st) }

      before do
        postgres_server.strand.update(label: "wait_recovery_completion")
        postgres_resource.update(parent:)
      end

      [Sshable::SshError.new("psql", "", "connection to server failed", 2, nil), Errno::ECONNREFUSED.new].each do |error|
        it "retries after #{error.class} while the restored server still recovers" do
          expect(fresh_nx.postgres_resource.parent.representative_server.vm.sshable).to receive(:_cmd).and_raise(error)
          expect(Clog).to receive(:emit).with("Could not write WAL on the parent", hash_including(parent_ubid: parent.ubid))
          expect { fresh_nx.trigger_pg_current_xact_id_on_parent }.to nap(5)
        end
      end

      it "stops when the restored server is up without it" do
        postgres_server.strand.update(label: "wait")
        expect(fresh_nx.postgres_resource.parent.representative_server.vm.sshable).not_to receive(:_cmd)
        expect { fresh_nx.trigger_pg_current_xact_id_on_parent }.to exit({"msg" => "recovery finished without the parent"})
      end

      it "stops when the servers of the parent are gone" do
        parent.representative_server.destroy
        expect { fresh_nx.trigger_pg_current_xact_id_on_parent }.to exit({"msg" => "parent is gone"})
      end

      it "stops when the parent is gone, so that the restore can finish" do
        st.update(label: "initialize_certificates")
        child = Strand.create(parent_id: st.id, prog: "Postgres::PostgresResourceNexus", label: "trigger_pg_current_xact_id_on_parent", stack: [{"subject_id" => postgres_resource.id}])
        parent.representative_server.destroy
        parent.destroy
        child.run
        expect(child.exitval).to eq({"msg" => "parent is gone"})
      end
    end
  end

  {"v2" => :postgres_service_hostname, "v3" => :postgres_service_hostname_v3}.each do |hostname_version, config_var|
    describe "#refresh_dns_record for hostname version #{hostname_version}" do
      let(:name) { postgres_resource.name }
      let(:hostname) { postgres_resource.hostname + "." }
      let(:private_hostname) { postgres_resource.private_hostname + "." }

      before do
        expect(Config).to receive(config_var).and_return("pg.example.com").at_least(:once)
        postgres_resource.update(hostname_version:)
      end

      it "creates dns records and hops" do
        postgres_server
        dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        nx.incr_initial_provisioning

        dns_zone.insert_record(record_name: hostname, type: "A", ttl: 10, data: "2.3.4.5")
        dns_zone.insert_record(record_name: hostname, type: "AAAA", ttl: 10, data: "2::1")
        dns_zone.insert_record(record_name: private_hostname, type: "A", ttl: 10, data: "127.0.0.1")
        dns_zone.insert_record(record_name: private_hostname, type: "AAAA", ttl: 10, data: "::1")
        DnsRecord.where(dns_zone_id: dns_zone.id).update(created_at: Time.now - 10)

        expect { nx.refresh_dns_record }.to hop("initialize_certificates")

        ds = DnsRecord.where(dns_zone_id: dns_zone.id)
          .exclude(:tombstoned)
          .distinct(:name, :type)
          .reverse(:name, :type, :created_at)
        expect(ds.select_map([:type, :name, :data])).to eq [
          ["AAAA", private_hostname, postgres_server.vm.private_ipv6_string],
          ["A", private_hostname, postgres_server.vm.private_ipv4_string],
          ["AAAA", hostname, postgres_server.vm.ip6_string],
          ["A", hostname, postgres_server.vm.ip4_string],
        ]
        expect(DnsRecord.where(dns_zone_id: dns_zone.id).where(:tombstoned).select_order_map([:type, :name, :data])).to eq [
          ["A", hostname, "2.3.4.5"],
          ["A", private_hostname, "127.0.0.1"],
          ["AAAA", hostname, "2::1"],
          ["AAAA", private_hostname, "::1"],
        ]
      end

      it "does not create public AAAA record if one does not exist" do
        postgres_server
        dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        nx.incr_initial_provisioning
        expect { nx.refresh_dns_record }.to hop("initialize_certificates")
        expect(DnsRecord.where(dns_zone_id: dns_zone.id).select_order_map([:type, :name])).to eq [
          ["A", hostname],
          ["A", private_hostname],
          ["AAAA", private_hostname],
        ]
      end

      it "updates public AAAA record if it already exists" do
        dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        dns_zone.insert_record(record_name: postgres_server.resource.hostname, type: "AAAA", ttl: 10, data: "::1")
        DnsRecord.where(dns_zone_id: dns_zone.id).update(created_at: Time.now - 60)
        nx.incr_initial_provisioning
        expect { nx.refresh_dns_record }.to hop("initialize_certificates")
        DnsRecord.where(dns_zone_id: dns_zone.id).where { created_at < Time.now - 10 }.destroy
        expect(DnsRecord.where(dns_zone_id: dns_zone.id).exclude(:tombstoned).select_order_map([:type, :name])).to eq [
          ["A", hostname],
          ["A", private_hostname],
          ["AAAA", hostname],
          ["AAAA", private_hostname],
        ]
      end

      it "creates CNAME DNS records for AWS instances" do
        postgres_server
        ipv4_dns_name = "ec2-44-224-119-46.us-west-2.compute.amazonaws.com"
        AwsInstance.create_with_id(postgres_server.vm, ipv4_dns_name:)
        postgres_resource.location.update(provider: "aws")
        dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        nx.incr_initial_provisioning
        expect { nx.refresh_dns_record }.to hop("initialize_certificates")
        expect(DnsRecord.where(dns_zone_id: dns_zone.id).select_order_map([:type, :name, :data])).to eq [["CNAME", hostname, ipv4_dns_name + "."]]
      end

      it "hops even if dns zone is not configured" do
        postgres_server
        nx.incr_initial_provisioning
        expect { nx.refresh_dns_record }.to hop("initialize_certificates")
        expect(Semaphore.where(strand_id: st.id, name: "refresh_certificates").count).to eq 0
      end

      it "refreshes the server certificate for a new representative server if dns zone is not configured" do
        standby = create_postgres_server(resource: postgres_resource, is_representative: false)
        root_cert, root_cert_key = Util.create_root_certificate(common_name: "Test Root CA", duration: 60 * 60 * 24 * 365 * 5)
        postgres_resource.update(root_cert_1: root_cert, root_cert_key_1: root_cert_key, root_cert_2: root_cert, root_cert_key_2: root_cert_key, server_cert: root_cert, client_root_cert_1: root_cert, client_root_cert_key_1: root_cert_key, client_root_cert_2: root_cert, client_root_cert_key_2: root_cert_key)
        postgres_server.update(is_representative: false)
        standby.update(is_representative: true)

        expect { nx.refresh_dns_record }.to hop("wait")
        expect(Semaphore.where(strand_id: st.id, name: "refresh_certificates").count).to eq 1
        expect { nx.wait }.to hop("refresh_certificates")
        expect { nx.refresh_certificates }.to hop("wait")

        sans = OpenSSL::X509::Certificate.new(postgres_resource.reload.server_cert)
          .extensions
          .find { it.oid == "subjectAltName" }
          .value
          .split(", ")
        expect(sans).to eq ["DNS:#{postgres_resource.identity}", "IP Address:#{standby.vm.ip4_string}", "IP Address:#{standby.vm.private_ipv4_string}"]
        expect(Semaphore.where(strand_id: standby.strand.id, name: "refresh_certificates").count).to eq 1
      end

      it "does not refresh certificates if dns zone is configured" do
        postgres_server
        DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        expect { nx.refresh_dns_record }.to hop("wait")
        expect(Semaphore.where(strand_id: st.id, name: "refresh_certificates").count).to eq 0
      end

      it "publishes only the private A record for GCP and moves it to a new representative server" do
        standby = create_postgres_server(resource: postgres_resource, is_representative: false)
        primary_ip = postgres_server.vm.private_ipv4_string
        standby_ip = standby.vm.private_ipv4_string
        expect(standby_ip).not_to eq primary_ip
        postgres_resource.update(location_id: Location[name: "gcp-us-central1"].id)
        dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        dns_zone.insert_record(record_name: private_hostname, type: "AAAA", ttl: 10, data: "fd00::2")

        expect { nx.refresh_dns_record }.to hop("wait")
        records = DnsRecord.where(dns_zone_id: dns_zone.id, name: private_hostname)
        expect(records.select_order_map([:type, :data, :tombstoned])).to eq [
          ["A", primary_ip, false],
          ["AAAA", "fd00::2", false],
          ["AAAA", "fd00::2", true],
        ]

        postgres_server.update(is_representative: false)
        standby.update(is_representative: true)
        expect { described_class.new(st).refresh_dns_record }.to hop("wait")
        expect(records.where(type: "A").select_map([:data, :tombstoned])).to contain_exactly(
          [primary_ip, false], [primary_ip, true], [standby_ip, false],
        )
      end

      it "hops to wait if initial_provisioning is not set even with dns zone" do
        postgres_server
        DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
        expect { nx.refresh_dns_record }.to hop("wait")
      end
    end
  end

  describe "#initialize_certificates" do
    it "hops to wait_servers after creating certificates" do
      pr = create_postgres_resource(project:, location_id:)
      pr.update(root_cert_1: nil, root_cert_key_1: nil, root_cert_2: nil, root_cert_key_2: nil, server_cert: nil, server_cert_key: nil,
        client_root_cert_1: nil, client_root_cert_key_1: nil, client_root_cert_2: nil, client_root_cert_key_2: nil, client_cert: nil, client_cert_key: nil, hostname_version: "v2")
      Firewall.create(name: "#{pr.ubid}-internal-firewall", location_id:, project: postgres_project)
      expect(Config).to receive(:postgres_service_hostname).and_return("pg.example.com").at_least(:once)
      DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")

      init_nx = described_class.new(pr.strand)
      expect { init_nx.initialize_certificates }.to hop("wait_servers")
      pr.reload
      expect(pr.root_cert_1).not_to be_nil
      expect(pr.root_cert_key_1).not_to be_nil
      expect(pr.root_cert_2).not_to be_nil
      expect(pr.root_cert_key_2).not_to be_nil
      expect(pr.server_cert).not_to be_nil
      expect(pr.server_cert_key).not_to be_nil
      expect(pr.client_root_cert_1).not_to be_nil
      expect(pr.client_root_cert_key_1).not_to be_nil
      expect(pr.client_root_cert_2).not_to be_nil
      expect(pr.client_root_cert_key_2).not_to be_nil
      expect(pr.client_cert).not_to be_nil
      expect(pr.client_cert_key).not_to be_nil

      sans = OpenSSL::X509::Certificate.new(pr.server_cert)
        .extensions
        .find { it.oid == "subjectAltName" }
        .value
        .split(", ")
      expect(sans).to eq %W[DNS:#{pr.ubid}.pg.example.com DNS:#{pr.hostname} DNS:#{pr.private_hostname}]
    end

    it "uses wildcards for v3 certificates" do
      pr = create_postgres_resource(project:, location_id:)
      pr.update(hostname_version: "v3", root_cert_1: nil, root_cert_key_1: nil, root_cert_2: nil, root_cert_key_2: nil, server_cert: nil, server_cert_key: nil,
        client_root_cert_1: nil, client_root_cert_key_1: nil, client_root_cert_2: nil, client_root_cert_key_2: nil, client_cert: nil, client_cert_key: nil)
      DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")

      init_nx = described_class.new(pr.strand)
      expect { init_nx.initialize_certificates }.to hop("wait_servers")

      sans = OpenSSL::X509::Certificate.new(pr.reload.server_cert)
        .extensions
        .find { it.oid == "subjectAltName" }
        .value
        .split(", ")
      expect(sans).to eq %W[DNS:#{pr.ubid}.pg.ubicloud.app DNS:*.#{pr.ubid}.pg.ubicloud.app DNS:*.#{pr.ubid}.private.pg.ubicloud.app]
    end

    it "uses IP subject alternative names without a dns zone" do
      postgres_resource.update(root_cert_1: nil, server_cert: nil, client_root_cert_1: nil)
      vm = postgres_server.vm

      expect { nx.initialize_certificates }.to hop("wait_servers")

      sans = OpenSSL::X509::Certificate.new(postgres_resource.reload.server_cert)
        .extensions
        .find { it.oid == "subjectAltName" }
        .value
        .split(", ")
      expect(sans).to eq ["DNS:#{postgres_resource.identity}", "IP Address:#{vm.ip4_string}", "IP Address:#{vm.private_ipv4_string}"]
    end

    it "hops is using a publicly signed certificate and initial cert is already creted" do
      nx.postgres_resource.update(hostname_version: "v3")
      refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true})
      expect { nx.initialize_certificates }.to hop("wait_servers")
    end

    it "naps if needing an initial cert and one is not available" do
      nx.postgres_resource.update(hostname_version: "v3")
      refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true, "initial_cert_id" => Cert.create(hostname: "*.#{postgres_resource.ubid}.pg.example.com").id})
      expect { nx.initialize_certificates }.to nap(600)
    end

    it "uses initial cert if avaliable" do
      expect(Config).to receive(:postgres_service_hostname_v3).and_return("pg.example.com").at_least(:once)
      DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
      cert, csr_key = Util.create_certificate(subject: "/CN=" + postgres_resource.cert_hostname, duration: 60 * 60 * 24 * 30 * 3)
      nx.postgres_resource.update(hostname_version: "v3", server_cert: nil)
      refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true, "initial_cert_id" => Cert.create(hostname: "*.#{postgres_resource.ubid}.pg.example.com", cert: cert.to_s, csr_key: csr_key.to_der).id})
      expect { nx.initialize_certificates }.to hop("wait_servers")
      expect(nx.postgres_resource.server_cert).to eq cert.to_s
      expect(nx.postgres_resource.server_cert_key).to eq OpenSSL::PKey::EC.new(csr_key.to_der).to_pem
    end

    it "naps if there are children" do
      st.update(label: "initialize_certificates")
      Strand.create(parent: st, prog: "Postgres::PostgresResourceNexus", label: "trigger_pg_current_xact_id_on_parent", lease: Time.now + 10)

      nx.postgres_resource.update(root_cert_1: "rc1", client_root_cert_1: "crc1")
      expect { nx.initialize_certificates }.to nap(5)
      expect(nx.postgres_resource.this
        .where(root_cert_1: "rc1", client_root_cert_1: "crc1")
        .count).to eq 1
    end
  end

  describe "#refresh_certificates" do
    before do
      cert_pem, key_pem = Util.create_root_certificate(common_name: "Test Root CA", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.update(root_cert_1: cert_pem, root_cert_key_1: key_pem, root_cert_2: cert_pem, root_cert_key_2: key_pem, server_cert: cert_pem, server_cert_key: key_pem, client_root_cert_1: cert_pem, client_root_cert_key_1: key_pem, client_root_cert_2: cert_pem, client_root_cert_key_2: key_pem, client_cert: cert_pem, client_cert_key: key_pem)
    end

    it "rotates root certificate if root_cert_1 is close to expiration" do
      postgres_server
      short_cert_pem, short_key_pem = Util.create_root_certificate(common_name: "Test Root CA", duration: 60 * 60 * 24 * 30 * 4)
      postgres_resource.update(root_cert_1: short_cert_pem, root_cert_key_1: short_key_pem)

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end

    it "rotates client root certificate if client_root_cert_1 is close to expiration" do
      postgres_server
      short_cert_pem, short_key_pem = Util.create_root_certificate(common_name: "Test Client Root CA", duration: 60 * 60 * 24 * 30 * 4)
      postgres_resource.update(client_root_cert_1: short_cert_pem, client_root_cert_key_1: short_key_pem)

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end
  end

  describe "#refresh_certificates", "with dns_zone" do
    before do
      cert_pem, key_pem = Util.create_root_certificate(common_name: "Test Root CA", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.update(root_cert_1: cert_pem, root_cert_key_1: key_pem, root_cert_2: cert_pem, root_cert_key_2: key_pem, server_cert: cert_pem, server_cert_key: key_pem, client_root_cert_1: cert_pem, client_root_cert_key_1: key_pem, client_root_cert_2: cert_pem, client_root_cert_key_2: key_pem, client_cert: cert_pem, client_cert_key: key_pem)
      DnsZone.create(project_id: postgres_project.id, name: "postgres.ubicloud.com")
      allow(Config).to receive(:postgres_service_hostname).and_return("postgres.ubicloud.com")
    end

    it "rotates server certificate if it is close to expiration" do
      postgres_server
      short_cert_pem, short_key_pem = Util.create_certificate(
        subject: "/CN=Test Server",
        extensions: ["keyUsage=digitalSignature"],
        duration: 60 * 60 * 24 * 29,
        issuer_cert: OpenSSL::X509::Certificate.new(postgres_resource.root_cert_1),
        issuer_key: OpenSSL::PKey::EC.new(postgres_resource.root_cert_key_1),
      ).map(&:to_pem)
      postgres_resource.update(server_cert: short_cert_pem, server_cert_key: short_key_pem)

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end

    it "rotates server certificate if refresh_certificate semaphore is set" do
      postgres_server
      nx.incr_refresh_certificates

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end

    it "rotates server certificate using root_cert_2 if root_cert_1 is close to expiration" do
      postgres_server
      short_cert_pem, short_key_pem = Util.create_root_certificate(common_name: "Test Root CA", duration: 60 * 60 * 24 * 360)
      short_server_cert_pem, short_server_key_pem = Util.create_certificate(
        subject: "/CN=Test Server",
        extensions: ["keyUsage=digitalSignature"],
        duration: 60 * 60 * 24 * 29,
        issuer_cert: OpenSSL::X509::Certificate.new(postgres_resource.root_cert_1),
        issuer_key: OpenSSL::PKey::EC.new(postgres_resource.root_cert_key_1),
      ).map(&:to_pem)
      postgres_resource.update(root_cert_1: short_cert_pem, root_cert_key_1: short_key_pem, server_cert: short_server_cert_pem, server_cert_key: short_server_key_pem)

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end

    it "rotates client certificate using client_root_cert_2 if client_root_cert_1 is close to expiration" do
      postgres_server
      short_client_root_pem, short_client_root_key_pem = Util.create_root_certificate(common_name: "Test Client Root CA", duration: 60 * 60 * 24 * 360)
      short_server_cert_pem, short_server_key_pem = Util.create_certificate(
        subject: "/CN=Test Server",
        extensions: ["keyUsage=digitalSignature"],
        duration: 60 * 60 * 24 * 29,
        issuer_cert: OpenSSL::X509::Certificate.new(postgres_resource.root_cert_1),
        issuer_key: OpenSSL::PKey::EC.new(postgres_resource.root_cert_key_1),
      ).map(&:to_pem)
      postgres_resource.update(client_root_cert_1: short_client_root_pem, client_root_cert_key_1: short_client_root_key_pem, server_cert: short_server_cert_pem, server_cert_key: short_server_key_pem)

      expect { nx.refresh_certificates }.to hop("wait")
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
    end

    it "works when using publicly signed certificates" do
      DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
      postgres_server
      short_server_cert_pem, short_server_key_pem = Util.create_certificate(
        subject: "/CN=Test Server",
        extensions: ["keyUsage=digitalSignature"],
        duration: 60 * 60 * 24 * 12,
        issuer_cert: OpenSSL::X509::Certificate.new(postgres_resource.root_cert_1),
        issuer_key: OpenSSL::PKey::EC.new(postgres_resource.root_cert_key_1),
      ).map(&:to_pem)
      short_client_cert_pem, short_client_key_pem = Util.create_certificate(
        subject: "/CN=Test Server",
        extensions: ["keyUsage=digitalSignature"],
        duration: 60 * 60 * 24 * 29,
        issuer_cert: OpenSSL::X509::Certificate.new(postgres_resource.client_root_cert_1),
        issuer_key: OpenSSL::PKey::EC.new(postgres_resource.client_root_cert_key_1),
      ).map(&:to_pem)
      postgres_resource.update(server_cert: short_server_cert_pem, server_cert_key: short_server_key_pem, client_cert: short_client_cert_pem, client_cert_key: short_client_key_pem, hostname_version: "v3")

      refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true})
      expect { nx.refresh_certificates }.to hop("wait")
      expect(postgres_resource.server_cert).to eq short_server_cert_pem
      expect(postgres_resource.server_cert_key).to eq short_server_key_pem
      expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates").first).to exist
      expect(postgres_resource.strand.stack[0]["refresh_cert_id"]).to eq postgres_resource.strand.stack[0]["current_cert_id"]
      cert = Cert.with_pk!(postgres_resource.strand.stack[0]["refresh_cert_id"])
      expect(cert.hostname).to eq "*.#{postgres_resource.ubid}.pg.ubicloud.app"
      expect(cert.private_hostname).to eq "*.#{postgres_resource.ubid}.private.pg.ubicloud.app"
      expect(cert.strand.label).to eq "start"
      expect(cert.strand.stack[0]["waiting_strand_id"]).to eq postgres_resource.id
      expect(cert.strand.stack[0]["wakeup_semaphore"]).to eq "cert_renewed"
      expect(cert.strand.stack[0]["remaining_auto_restarts"]).to eq 100
    end
  end

  describe "#wait_servers" do
    it "naps if server not ready" do
      postgres_server
      expect { nx.wait_servers }.to nap(5)
    end

    it "hops if server is ready" do
      postgres_server.strand.update(label: "wait")
      expect { nx.wait_servers }.to hop("update_billing_records")
    end
  end

  describe "#update_billing_records" do
    it "skips to wait if project is not billable" do
      postgres_server
      project.update(billable: false)
      expect { nx.update_billing_records }.to hop("wait")
      expect(BillingRecord.where(resource_id: postgres_resource.id)).to be_empty
    end

    it "creates billing record for cores and storage then hops" do
      postgres_server
      project.update(billable: true)

      expect { nx.update_billing_records }.to hop("wait")
      expect(BillingRecord.where(resource_id: postgres_resource.id).count).to eq(2)
      expect(BillingRecord.where(resource_id: postgres_resource.id).map { it.resource_tags["slot"] }).to contain_exactly("primary-vcpu", "primary-storage")
    end

    it "creates standby billing records for HA enabled resources" do
      postgres_server
      postgres_resource.update(ha_type: "async")
      project.update(billable: true)

      expect { nx.update_billing_records }.to hop("wait")
      expect(BillingRecord.where(resource_id: postgres_resource.id).count).to eq(4)
      expect(BillingRecord.where(resource_id: postgres_resource.id).map { it.billing_rate["resource_type"] }).to include("PostgresStandbyVCpu", "PostgresStandbyStorage")
      expect(BillingRecord.where(resource_id: postgres_resource.id).map { it.resource_tags["slot"] }).to contain_exactly("primary-vcpu", "primary-storage", "standby-vcpu-0", "standby-storage-0")
    end

    it "bills vcpu and storage on the family rows for n2d resources" do
      postgres_server.vm.update(family: "n2d-highmem", vcpus: 8, cpu_percent_limit: nil)
      postgres_resource.update(location_id: Location[name: "gcp-us-central1"].id)
      project.update(billable: true)

      expect { nx.update_billing_records }.to hop("wait")
      rates = BillingRecord.where(resource_id: postgres_resource.id).to_h { [it.resource_tags["slot"], it.billing_rate] }
      expect(rates["primary-vcpu"]["resource_family"]).to eq("standard-n2d-highmem")
      expect(rates["primary-storage"]["resource_family"]).to eq("standard-n2d-highmem")
      expect(rates["primary-storage"]["unit_price"]).to be > 0
    end

    it "bills storage on the flavor row for families with storage included" do
      postgres_server.vm.update(family: "c4a-standard-lssd", vcpus: 8, arch: "arm64", cpu_percent_limit: nil)
      postgres_resource.update(location_id: Location[name: "gcp-us-central1"].id)
      project.update(billable: true)

      expect { nx.update_billing_records }.to hop("wait")
      storage = BillingRecord.where(resource_id: postgres_resource.id).find { it.resource_tags["slot"] == "primary-storage" }
      expect(storage.billing_rate["resource_family"]).to eq("standard")
    end

    it "does not recreate billing records when they match existing records" do
      postgres_server
      project.update(billable: true)

      vcpu_rate_id = BillingRate.from_resource_properties("PostgresVCpu", "standard-standard", "hetzner-fsn1", false)["id"]
      storage_rate_id = BillingRate.from_resource_properties("PostgresStorage", "standard", "hetzner-fsn1", false)["id"]
      br_vcpu = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: vcpu_rate_id,
        amount: 2,
        resource_tags: {"slot" => "primary-vcpu"},
      )
      br_storage = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: storage_rate_id,
        amount: 64,
        resource_tags: {"slot" => "primary-storage"},
      )

      expect { nx.update_billing_records }.to hop("wait")

      expect(br_vcpu.reload.span.end).to be_nil
      expect(br_storage.reload.span.end).to be_nil
      expect(BillingRecord.where(resource_id: postgres_resource.id).count).to eq(2)
    end

    it "finalizes old and creates new billing records when amount changes" do
      postgres_server
      project.update(billable: true)

      past_span = Sequel.pg_range((Time.now - 3600)..)
      vcpu_rate_id = BillingRate.from_resource_properties("PostgresVCpu", "standard-standard", "hetzner-fsn1", false)["id"]
      storage_rate_id = BillingRate.from_resource_properties("PostgresStorage", "standard", "hetzner-fsn1", false)["id"]
      br_vcpu = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: vcpu_rate_id,
        amount: 4,
        span: past_span,
        resource_tags: {"slot" => "primary-vcpu"},
      )
      br_storage = BillingRecord.create(
        project_id: project.id,
        resource_id: postgres_resource.id,
        resource_name: postgres_resource.name,
        billing_rate_id: storage_rate_id,
        amount: 128,
        span: past_span,
        resource_tags: {"slot" => "primary-storage"},
      )

      expect { nx.update_billing_records }.to hop("wait")

      expect(br_vcpu.reload.span.end).not_to be_nil
      expect(br_storage.reload.span.end).not_to be_nil

      active_records = postgres_resource.active_billing_records
      expect(active_records.count).to eq(2)
      expect(active_records.map(&:amount).sort).to eq([2, 64])
    end
  end

  describe "#wait" do
    before { postgres_server }

    it "hops to update_billing_records when update_billing_records is set" do
      nx.incr_update_billing_records
      expect { nx.wait }.to hop("update_billing_records")
    end

    it "hops to refresh_dns_record when refresh_dns_record is set" do
      nx.incr_refresh_dns_record
      expect { nx.wait }.to hop("refresh_dns_record")
    end

    it "hops to refresh_certificates if the certificate is checked more than 1 months ago" do
      postgres_resource.update(certificate_last_checked_at: Time.now - 60 * 60 * 24 * 30 - 1)
      expect { nx.wait }.to hop("refresh_certificates")
    end

    it "hops to refresh_certificates if the certificate is checked more than 7 days ago if using publicly signed certificates" do
      postgres_resource.update(certificate_last_checked_at: Time.now - 60 * 60 * 24 * 7 - 1)
      refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true})
      expect { nx.wait }.to hop("refresh_certificates")
    end

    it "hops to refresh_certificates when refresh_certificates is set" do
      nx.incr_refresh_certificates
      expect { nx.wait }.to hop("refresh_certificates")
    end

    context "when cert_renewed is set" do
      let(:cert) do
        Prog::Vnet::CertNexus.assemble(postgres_resource.cert_hostname, postgres_resource.dns_zone.id, private_hostname: postgres_resource.cert_private_hostname).subject
      end

      before do
        DnsZone.create(project_id: postgres_project.id, name: "postgres.ubicloud.com")
        allow(Config).to receive(:postgres_service_hostname_v3).and_return("postgres.ubicloud.com")
        refresh_frame(nx, new_values: {"use_publicly_signed_certificates" => true, "refresh_cert_id" => cert.id})
        nx.incr_cert_renewed
      end

      it "updates the server cert, refreshes server certificates, and decrements the semaphore" do
        server_cert, server_cert_key = Util.create_certificate(
          subject: "/CN=Test Server",
          extensions: ["keyUsage=digitalSignature"],
          duration: 60 * 60 * 24 * 29,
        )
        cert.update(cert: server_cert.to_pem, csr_key: server_cert_key.to_der)
        expect { nx.wait }.to nap(0)
        expect(postgres_resource.reload.server_cert).to eq server_cert.to_pem
        expect(postgres_resource.server_cert_key).to eq server_cert_key.to_pem
        expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates")).not_to be_empty
        expect(Semaphore.where(strand_id: st.id, name: "cert_renewed")).to be_empty
        expect(st.stack[0]).not_to have_key("refresh_cert_id")
      end

      it "pages and decrements the semaphore if the cert is not available" do
        expect { nx.wait }.to nap(0)
        expect(Page.first.summary).to eq "Cert not available after cert_renewed semaphore set for #{postgres_resource.ubid}"
        expect(Semaphore.where(strand_id: st.id, name: "cert_renewed")).to be_empty
        expect(Semaphore.where(strand_id: postgres_server.strand.id, name: "refresh_certificates")).to be_empty
      end
    end

    it "calls handle_storage_auto_scale when check_disk_usage is set and decrements the semaphore" do
      nx.incr_check_disk_usage
      expect(nx.postgres_resource).to receive(:handle_storage_auto_scale)
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: st.id, name: "check_disk_usage")).to be_empty
    end

    context "with dns zone and representative server" do
      let(:checker) { DnsChecker::Checker.new(nil) }
      let(:vm) { postgres_resource.representative_server.vm }

      before do
        allow(Config).to receive_messages(postgres_service_project_id: project.id, postgres_service_hostname_v3: "pg.example.com")
        dns_zone = DnsZone.create(project_id: project.id, name: "pg.example.com")
        dns_zone.insert_record(record_name: postgres_resource.hostname, type: "AAAA", ttl: 10, data: vm.ip6_string)
        allow(DnsChecker::Checker).to receive(:new).and_return(checker)
      end

      def expect_dns_checks(times: 1)
        expect(checker).to receive(:check).with(:A, postgres_resource.hostname, vm.ip4_string).exactly(times).times
        expect(checker).to receive(:check).with(:AAAA, postgres_resource.hostname, vm.ip6_string).exactly(times).times
        expect(checker).to receive(:check).with(:A, postgres_resource.private_hostname, vm.private_ipv4_string).exactly(times).times
        expect(checker).to receive(:check).with(:AAAA, postgres_resource.private_hostname, vm.private_ipv6_string).exactly(times).times
      end

      it "does not check dns records if they were recently checked" do
        refresh_frame(nx, new_values: {"dns_checked_at" => (Time.now - 270).to_i})
        expect(checker).not_to receive(:check)
        expect { nx.wait }.to nap(30)
      end

      it "checks dns records and does nothing if they match" do
        expect_dns_checks
        expect { nx.wait }.to nap(30)
        expect(Page.all).to eq []
      end

      it "checks dns records and pages if they don't match, resolving page when they match again" do
        expect_dns_checks(times: 2)
        checker.failures << {type: :A, record_name: postgres_resource.hostname, expected_value: vm.ip4_string, actual_value: "1.2.3.4"}
        expect { nx.wait }.to nap(30)
        expect(Page.count).to eq 1
        page = Page.first
        expect(page.summary).to eq "PostgreSQL DNS record lookup failure"
        expect(page.details).to eq({
          "dns_failures" => [{
            "type" => "A",
            "record_name" => postgres_resource.hostname,
            "actual_value" => "1.2.3.4",
            "expected_value" => vm.ip4_string,
          }],
          "related_resources" => [postgres_resource.ubid],
        })

        checker.failures.clear
        refresh_frame(nx, new_values: {"dns_checked_at" => (Time.now - 301).to_i})
        expect { nx.wait }.to nap(30)
          .and change { Semaphore.where(strand_id: page.id, name: "resolve").count }.from(0).to(1)
      end
    end
  end

  describe "#wait", "with postgres_server" do
    before do
      postgres_server.strand.update(label: "wait")
    end

    it "buds ConvergePostgresResource prog if needs_convergence? is true" do
      postgres_server.incr_recycle
      expect { nx.wait }.to nap(30)
      expect(st.children_dataset.where(prog: "Postgres::ConvergePostgresResource").first).to exist
    end
  end

  describe "#destroy" do
    it "adds destroy semaphore to children and hops to archive_remaining_wal" do
      postgres_server
      st.update(label: "destroy")
      child_st = Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent: st)
      nx.incr_destroy
      expect { nx.destroy }.to hop("archive_remaining_wal")
      expect(Semaphore.where(name: "destroy").select_order_map(:strand_id)).to eq [child_st.id]
    end

    it "destroys the private link service exposing the resource and allows for its teardown" do
      postgres_server
      postgres_resource.update(private_subnet_id: private_subnet.id)
      pls = PrivateLinkService.create(name: "pl", project_id: postgres_resource.project_id, location_id: private_subnet.location_id, private_subnet_id: private_subnet.id, postgres_resource_id: postgres_resource.id)
      Strand.create_with_id(pls, prog: "Vnet::Aws::PrivateLinkServiceNexus", label: "wait")
      st.update(label: "destroy")
      nx.incr_destroy
      expect(nx).to receive(:register_deadline).with(nil, 20 * 60, message: "finish destroying")
      expect { nx.destroy }.to hop("archive_remaining_wal")
      expect(pls.destroy_set?).to be true
      expect(pls.reload.postgres_resource_id).to eq postgres_resource.id
    end
  end

  describe "#archive_remaining_wal" do
    let(:sshable) { nx.representative_server.vm.sshable }
    let(:switch_query) { "SELECT pg_walfile_name(pg_switch_wal())" }
    let(:segment) { "000000020000000000000007" }

    def expect_waiting_segments(count)
      expect(sshable).to receive(:_cmd).with(/psql/, hash_including(stdin: /pg_ls_archive_statusdir\(\).*<= '#{segment}\.ready'/m)).and_return("#{count}\n")
    end

    before do
      MinioCluster.create(project_id: postgres_project.id, location_id:, name: "minio", admin_user: "admin", admin_password: "pw", root_cert_1: "ca")
      postgres_server.timeline.update(latest_backup_started_at: Time.now - 60 * 60)
    end

    it "completes the current segment and goes on once nothing waits for the archiver" do
      expect(sshable).to receive(:_cmd).with(/psql/, hash_including(stdin: switch_query)).and_return("#{segment}\n")
      expect_waiting_segments(0)
      expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
    end

    it "waits as long as the server answers, and puts the page off while the archiver makes progress" do
      refresh_frame(nx, new_values: {"last_wal_to_archive" => segment, "unarchived_wal_count" => 3, "wal_server_answered_at" => Time.now.to_i - 60 * 60, "deadline_at" => (Time.now + 60).to_s, "deadline_target" => nil})
      expect_waiting_segments(2)
      expect { nx.archive_remaining_wal }.to nap(5)
      expect(nx.unarchived_wal_count).to eq(2)
      expect(nx.wal_server_answered_at).to be_within(5).of(Time.now.to_i)
      deadline_at = nx.deadline_at
      expect(Time.new(deadline_at)).to be_within(5).of(Time.now + 15 * 60)

      nx.wal_server_answered_at -= 60 * 60
      expect_waiting_segments(2)
      expect { nx.archive_remaining_wal }.to nap(5)
      expect(nx.deadline_at).to eq(deadline_at)
      expect(nx.wal_server_answered_at).to be_within(5).of(Time.now.to_i)
    end

    it "stops waiting when an operator says so" do
      refresh_frame(nx, new_values: {"last_wal_to_archive" => segment, "wal_server_answered_at" => Time.now.to_i})
      nx.incr_destroy_without_archiving
      expect(sshable).not_to receive(:_cmd)
      expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
      expect(Time.new(nx.deadline_at)).to be_within(5).of(Time.now + 5 * 60)
    end

    it "leaves more time for the teardown of a private link service" do
      postgres_resource.update(private_subnet_id: private_subnet.id)
      PrivateLinkService.create(name: "pl", project_id: postgres_resource.project_id, location_id: private_subnet.location_id, private_subnet_id: private_subnet.id, postgres_resource_id: postgres_resource.id)
      nx.incr_destroy_without_archiving
      expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
      expect(Time.new(nx.deadline_at)).to be_within(5).of(Time.now + 20 * 60)
    end

    [Sshable::SshError.new("psql", "", "connection to server failed", 2, nil), Errno::ECONNREFUSED.new].each do |error|
      it "asks for a new segment after #{error.class}, as another server may have taken over" do
        refresh_frame(nx, new_values: {"last_wal_to_archive" => segment})
        expect(sshable).to receive(:_cmd).and_raise(error).twice
        expect(Clog).to receive(:emit).with("Could not archive the remaining WAL", hash_including(ubid: postgres_resource.ubid)).twice
        expect { nx.archive_remaining_wal }.to nap(5)
        expect(nx.last_wal_to_archive).to be_nil
        expect { nx.archive_remaining_wal }.to nap(5)
      end
    end

    it "gives up on a primary that has not answered for 2 minutes, also if a standby does" do
      create_postgres_server(resource: postgres_resource, timeline: postgres_server.timeline, is_representative: false, timeline_access: "fetch")
      refresh_frame(nx, new_values: {"unarchived_wal_count" => 3, "wal_server_answered_at" => Time.now.to_i - 110})
      expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED.new).twice
      expect { nx.archive_remaining_wal }.to nap(5)

      nx.wal_server_answered_at -= 10
      expect(Clog).to receive(:emit).with("Could not archive the remaining WAL", hash_including(ubid: postgres_resource.ubid))
      expect(Clog).to receive(:emit).with("Deleting a postgres resource with WAL that is not archived", {ubid: postgres_resource.ubid, unarchived_wal_count: 3})
      expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
    end

    describe "when the primary does not answer, but the one before it is kept" do
      let(:standby) { create_postgres_server(resource: postgres_resource, timeline: postgres_server.timeline, is_representative: false, timeline_access: "fetch") }
      let(:retired) {
        standby.incr_retired
        standby.strand.update(label: "wait_locked_out", stack: [{"fenced_by" => "host_routing", "retired_vm_stopped" => true}])
        standby
      }
      let(:retired_sshable) { @server.vm.sshable }

      def ask(server = PostgresServer[retired.id], **frame)
        @server = server
        refresh_frame(nx, new_values: {"archiving_server_id" => retired.id, "wal_server_answered_at" => Time.now.to_i}.merge(frame.transform_keys(&:to_s)))
        expect(PostgresServer).to receive(:[]).with(retired.id).and_return(@server).at_least(:once)
      end

      def expect_unit_state(state)
        expect(retired_sshable).to receive(:_cmd).with(/systemctl show --property ActiveState/, timeout: 15).and_return("#{state}\n").ordered
      end

      it "starts its VM and asks it" do
        retired
        refresh_frame(nx, new_values: {"last_wal_to_archive" => segment, "wal_server_answered_at" => Time.now.to_i - 2 * 60})
        expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED.new)
        expect { nx.archive_remaining_wal }.to nap(0)
        expect([nx.archiving_server_id, nx.last_wal_to_archive]).to eq([retired.id, nil])
        expect(retired.vm.start_set?).to be true
      end

      it "does not start a VM that was not stopped" do
        retired.strand.update(stack: [{"fenced_by" => "pg_stop"}])
        refresh_frame(nx, new_values: {"wal_server_answered_at" => Time.now.to_i - 2 * 60})
        expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED.new)
        expect { nx.archive_remaining_wal }.to nap(0)
        expect(retired.vm.start_set?).to be false
      end

      it "starts Postgres on its own timeline, closed to clients" do
        retired.vm.update(vm_host_id: create_vm_host(location_id:).id, ephemeral_net6: "2001:db8:1:2::/79")
        ask
        expect(@server.vm.vm_host.sshable).to receive(:_cmd).with(/ nft --file -\z/, timeout: 15, stdin: include("tcp dport { 5432, 6432 } drop")).and_return("").ordered
        expect_host_link_restored(@server.vm)
        expect_unit_state("inactive")
        expect(retired_sshable).to receive(:d_check).with("start_postgres").and_return("NotStarted").ordered
        expect(retired_sshable).to receive(:_cmd).with("sudo rm -f /dat/#{retired.version}/data/standby.signal && { sudo postgres/bin/lockout-hba #{retired.version} || true; } && sudo grep -q 'LOCKOUT MODE' /etc/postgresql/#{retired.version}/main/pg_hba.conf", timeout: 15).and_return("").ordered
        expect(retired_sshable).to receive(:_cmd).with(/\Aecho auto | sudo tee/, timeout: 15).and_return("").ordered
        expect(retired_sshable).to receive(:d_run).with("start_postgres", "sudo", "pg_ctlcluster", retired.version, "main", "start").ordered
        expect { nx.archive_remaining_wal }.to nap(5)
      end

      it "waits for Postgres to start, and for its archiver" do
        ask
        expect_unit_state("inactive")
        expect(retired_sshable).to receive(:d_check).with("start_postgres").and_return("InProgress")
        expect { nx.archive_remaining_wal }.to nap(5)

        expect_unit_state("active")
        expect(retired_sshable).to receive(:_cmd).with(/psql/, hash_including(stdin: switch_query)).and_return("#{segment}\n").ordered
        expect(retired_sshable).to receive(:_cmd).with(/psql/, hash_including(stdin: /pg_ls_archive_statusdir/)).and_return("1\n").ordered
        expect { nx.archive_remaining_wal }.to nap(5)

        expect_unit_state("active")
        expect(retired_sshable).to receive(:_cmd).with(/psql/, hash_including(stdin: /pg_ls_archive_statusdir/)).and_return("0\n").ordered
        expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
      end

      it "gives up if it does not answer for 6 minutes either" do
        ask(wal_server_answered_at: Time.now.to_i - 6 * 60)
        expect(retired_sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED.new).at_least(:once)
        expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
      end

      it "leaves it alone while it returns to service by itself" do
        ask
        @server.decr_retired
        expect(retired_sshable).not_to receive(:_cmd)
        expect { nx.archive_remaining_wal }.to nap(5)
      end
    end

    it "goes on at once if there is nothing to archive or to restore from" do
      postgres_server.timeline.update(latest_backup_started_at: nil)
      expect { nx.archive_remaining_wal }.to hop("wait_children_destroyed")
      MinioCluster.dataset.destroy
      expect { described_class.new(st).archive_remaining_wal }.to hop("wait_children_destroyed")
      postgres_server.update(timeline_access: "fetch")
      expect { described_class.new(st).archive_remaining_wal }.to hop("wait_children_destroyed")
      postgres_server.destroy
      expect { described_class.new(st.reload).archive_remaining_wal }.to hop("wait_children_destroyed")
    end
  end

  describe "#wait_children_destroyed" do
    it "naps if children still exist" do
      postgres_server
      st.update(label: "wait_children_destroyed")
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent: st)
      expect { nx.wait_children_destroyed }.to nap(5)
    end

    context "with internal firewall" do
      before do
        postgres_resource.update(private_subnet_id: private_subnet.id)
        Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location_id:, project: postgres_project)
      end

      {"v2" => :postgres_service_hostname, "v3" => :postgres_service_hostname_v3}.each do |hostname_version, config_var|
        it "triggers server deletion and waits until it is deleted for hostname version #{hostname_version}" do
          postgres_server
          postgres_resource.update(hostname_version:)
          expect(Config).to receive(config_var).and_return("pg.example.com").at_least(:once)
          dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")

          if hostname_version == "v3"
            cert = Prog::Vnet::CertNexus.assemble("test.postgres.exampe.com", dns_zone.id)
            refresh_frame(nx, new_values: {"current_cert_id" => cert.id})
          end
          expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})
          expected_destroy_strands = if hostname_version == "v3"
            [postgres_server.id, cert.id].sort
          else
            [postgres_server.id]
          end
          expect(Semaphore.where(name: "destroy").select_order_map(:strand_id)).to eq expected_destroy_strands
          expect(postgres_resource).not_to exist
        end
      end

      it "naps while a private link service is still being torn down" do
        postgres_server
        PrivateLinkService.create(name: "pl", project_id: postgres_resource.project_id, location_id: private_subnet.location_id, private_subnet_id: private_subnet.id, postgres_resource_id: postgres_resource.id)
        expect { nx.wait_children_destroyed }.to nap(5)
        expect(postgres_resource).to exist
      end

      it "completes destroy even if dns zone is not configured" do
        postgres_server
        expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})
        expect(postgres_resource).not_to exist
      end

      it "starts an independent strand to tear down log aggregation if a parseable stream is provisioned" do
        postgres_server
        ubid = postgres_resource.ubid
        postgres_resource.update(parseable_password: "dummy")

        expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})

        strand = Strand.first(prog: "Postgres::TeardownLogAggregation")
        expect(strand.label).to eq("start")
        expect(strand.parent_id).to be_nil
        expect(strand.stack[0]["ubid"]).to eq(ubid)
      end

      it "does not start a teardown strand if log aggregation was never set up" do
        postgres_server

        expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})

        expect(Strand.first(prog: "Postgres::TeardownLogAggregation")).to be_nil
      end

      it "resolves resource-keyed pages so they do not orphan after the resource is gone" do
        postgres_server
        tags = %w[PGStorageAutoScaleMaxSize PGStorageAutoScaleQuotaInsufficient PGStorageAutoScaleCanceled PostgresUpgradeFailed]
        pages = tags.map { Prog::PageNexus.assemble("#{postgres_resource.ubid} #{it}", [it, postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id).subject }
        pages << Prog::PageNexus.assemble("#{postgres_resource.ubid} has an expired deadline!", ["Deadline", postgres_resource.id, "Postgres::PostgresResourceNexus", "wait"], postgres_resource.ubid, resource_id: postgres_resource.id).subject
        decoy = Prog::PageNexus.assemble("#{postgres_server.ubid} PGDiskUsageHigh", ["PGDiskUsageHigh", postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id).subject

        expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})

        pages.each do |page|
          expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
        end
        expect(Semaphore.where(strand_id: decoy.id, name: "resolve").count).to eq(0)
      end

      it "resolves a page that predates resource_id and carries the resource id only in its tag" do
        legacy = Page.create(tag: Page.generate_tag(["PGStorageAutoScaleMaxSize", postgres_resource.id]))
        Strand.create_with_id(legacy, prog: "PageNexus", label: "wait")

        expect { nx.wait_children_destroyed }.to exit({"msg" => "postgres resource is deleted"})

        expect(Semaphore.where(strand_id: legacy.id, name: "resolve").count).to eq(1)
      end
    end
  end
end

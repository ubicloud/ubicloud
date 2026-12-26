# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresTimelineNexus do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:st) { postgres_timeline.strand }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  let(:private_subnet) { create_private_subnet }

  def create_minio_cluster(location_id: self.location_id, project_id: service_project.id)
    mc = MinioCluster.create(
      location_id:,
      project_id:,
      name: "minio-cluster-test",
      admin_user: "admin",
      admin_password: "secret",
      root_cert_1: "certs",
      private_subnet_id: private_subnet.id,
    )
    Strand.create_with_id(mc, prog: "Minio::MinioClusterNexus", label: "wait")
    mc
  end

  def create_private_subnet(
    name: "pg-subnet",
    location_id: self.location_id,
    net4: "172.0.0.0/26",
    net6: "fdfa:b5aa:14a3:4a3d::/64"
  )
    PrivateSubnet.create(name:, project:, location_id:, net4:, net6:)
  end

  def create_aws_location
    loc = Location.create(
      name: "us-west-2",
      display_name: "aws-us-west-2",
      ui_name: "AWS US West 2",
      visible: true,
      provider: "aws",
    )
    LocationCredentialAws.create_with_id(loc,
      access_key: "access-key-id",
      secret_key: "secret-access-key")
    LocationAz.create(location_id: loc.id, az: "a", zone_id: "az1")
    loc
  end

  def create_gcp_location
    loc = Location.create(
      name: "us-central1",
      display_name: "GCP US Central 1",
      ui_name: "gcp-us-central1",
      visible: true,
      provider: "gcp",
    )
    LocationCredentialGcp.create_with_id(loc,
      project_id: "test-gcp-project",
      service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
      credentials_json: '{"type":"service_account","project_id":"test-gcp-project"}')
    loc
  end

  def backup_fixture(days_ago:)
    Struct.new(:key, :last_modified).new(
      "basebackups_005/base_backup_stop_sentinel.json",
      Time.now - days_ago * 24 * 60 * 60,
    )
  end

  def mock_minio_client(methods = {})
    client = instance_double(Minio::Client, methods)
    expect(Minio::Client).to receive(:new).and_return(client)
    client
  end

  def mock_admin_minio_client(minio_cluster)
    client = instance_double(Minio::Client)
    expect(Minio::Client).to receive(:new).with(
      endpoint: minio_cluster.ip4_urls.first,
      access_key: minio_cluster.admin_user,
      secret_key: minio_cluster.admin_password,
      ssl_ca_data: minio_cluster.root_cert_1,
    ).and_return(client)
    client
  end

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
  end

  describe ".assemble" do
    it "throws an exception if parent is not found" do
      expect {
        described_class.assemble(location_id: Location::HETZNER_FSN1_ID, parent_id: PostgresResource.generate_uuid)
      }.to raise_error RuntimeError, "No existing parent"
    end

    it "throws an exception if location is not found" do
      expect {
        described_class.assemble(location_id: nil)
      }.to raise_error RuntimeError, "No existing location"
    end

    it "creates postgres timeline" do
      st = described_class.assemble(location_id: Location::HETZNER_FSN1_ID)

      expect(st.subject).to exist
    end

    it "inherits backup_period_hours from parent" do
      st_parent = described_class.assemble(location_id: Location::HETZNER_FSN1_ID)
      st_parent.subject.update(backup_period_hours: 6)
      st_child = described_class.assemble(location_id: Location::HETZNER_FSN1_ID, parent_id: st_parent.subject.id)
      expect(st_child.subject.backup_period_hours).to eq(6)
    end

    it "inherits the backup schedule from parent" do
      parent = described_class.assemble(location_id: Location::HETZNER_FSN1_ID).subject
      parent.update(backup_window_start_at: 5, backup_retention_days: 12, backup_period_hours: 6)
      child = described_class.assemble(location_id: Location::HETZNER_FSN1_ID, parent_id: parent.id).subject
      expect(child).to have_attributes(backup_window_start_at: 5, backup_retention_days: 12, backup_period_hours: 6)
    end

    it "prefers an explicit backup schedule over the parent's" do
      parent = described_class.assemble(location_id: Location::HETZNER_FSN1_ID).subject
      child = described_class.assemble(location_id: Location::HETZNER_FSN1_ID, parent_id: parent.id, backup_schedule: {backup_window_start_at: 2, backup_retention_days: 9}).subject
      expect(child).to have_attributes(backup_window_start_at: 2, backup_retention_days: 9, backup_period_hours: 24)
    end

    it "does not generate access_key/secret_key for GCP locations" do
      gcp_location = create_gcp_location
      tl = described_class.assemble(location_id: gcp_location.id).subject
      expect(tl.access_key).to be_nil
      expect(tl.secret_key).to be_nil
    end

    it "does not generate access_key/secret_key when AWS & Config.aws_postgres_iam_access" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)

      tl = described_class.assemble(location_id: Location::HETZNER_FSN1_ID).subject
      expect(tl.access_key).not_to be_nil
      expect(tl.secret_key).not_to be_nil

      location = Location.create(name: "l1", display_name: "l1", ui_name: "l1", visible: true, provider: "aws")
      tl = described_class.assemble(location_id: location.id).subject
      expect(tl.access_key).to be_nil
      expect(tl.secret_key).to be_nil
    end
  end

  describe "#start" do
    describe "when blob storage is minio" do
      it "creates user and policies and hops" do
        minio_cluster = create_minio_cluster
        admin_client = mock_admin_minio_client(minio_cluster)

        expect(admin_client).to receive(:admin_add_user).with(postgres_timeline.access_key, postgres_timeline.secret_key).and_return(200)
        expect(admin_client).to receive(:admin_policy_add).with(postgres_timeline.ubid, postgres_timeline.blob_storage_policy).and_return(200)
        expect(admin_client).to receive(:admin_policy_set).with(postgres_timeline.ubid, postgres_timeline.access_key).and_return(200)
        expect { nx.start }.to hop("setup_bucket")
      end
    end

    describe "when blob storage is aws s3" do
      def move_timeline_to_aws
        aws_location = create_aws_location
        postgres_timeline.update(location_id: aws_location.id)
        resource = create_postgres_resource(project:, location_id: aws_location.id)
        aws_private_subnet = create_private_subnet(
          name: "aws-pg-subnet",
          location_id: aws_location.id,
          net4: "172.0.1.0/26",
          net6: "fdfa:b5aa:14a3:4a3e::/64",
        )
        resource.update(private_subnet_id: aws_private_subnet.id)
        server = create_postgres_server(resource:, timeline: postgres_timeline)
        server.strand.update(label: "wait")
      end

      it "creates user and policies and hops" do
        move_timeline_to_aws

        iam_client = Aws::IAM::Client.new(stub_responses: true)
        iam_client.stub_responses(:create_user)
        iam_client.stub_responses(:create_policy)
        iam_client.stub_responses(:attach_user_policy)
        iam_client.stub_responses(:create_access_key, access_key: {access_key_id: "access-key", secret_access_key: "secret-key", user_name: "username", status: "Active"})

        location_credential = nx.postgres_timeline.location.location_credential_aws
        expect(location_credential).to receive(:iam_client).and_return(iam_client).at_least(:once)
        expect(location_credential).to receive(:aws_iam_account_id).and_return("123456789012")

        expect { nx.start }.to hop("setup_bucket")

        postgres_timeline.reload
        expect(postgres_timeline.access_key).to eq("access-key")
        expect(postgres_timeline.secret_key).to eq("secret-key")
      end

      it "reuses the policy and user left behind by a previous attempt" do
        move_timeline_to_aws
        ubid = postgres_timeline.ubid

        iam_client = Aws::IAM::Client.new(stub_responses: true)
        iam_client.stub_responses(:create_policy, Aws::IAM::Errors::EntityAlreadyExists.new(nil, "policy already exists"))
        iam_client.stub_responses(:create_user, Aws::IAM::Errors::EntityAlreadyExists.new(nil, "user already exists"))
        iam_client.stub_responses(:attach_user_policy)
        iam_client.stub_responses(:list_access_keys, access_key_metadata: [{access_key_id: "stale-key", user_name: ubid}])
        iam_client.stub_responses(:delete_access_key)
        iam_client.stub_responses(:create_access_key, access_key: {access_key_id: "access-key", secret_access_key: "secret-key", user_name: "username", status: "Active"})

        location_credential = nx.postgres_timeline.location.location_credential_aws
        expect(location_credential).to receive(:iam_client).and_return(iam_client).at_least(:once)
        expect(location_credential).to receive(:aws_iam_account_id).and_return("123456789012").at_least(:once)

        expect(iam_client).to receive(:attach_user_policy).with(user_name: ubid, policy_arn: "arn:aws:iam::123456789012:policy/#{ubid}").and_call_original
        expect(iam_client).to receive(:delete_access_key).with(user_name: ubid, access_key_id: "stale-key").and_call_original

        expect { nx.start }.to hop("setup_bucket")

        postgres_timeline.reload
        expect(postgres_timeline.access_key).to eq("access-key")
        expect(postgres_timeline.secret_key).to eq("secret-key")
      end

      it "sets up blob storage for a timeline whose leader is gone" do
        aws_location = create_aws_location
        postgres_timeline.update(location_id: aws_location.id)

        iam_client = Aws::IAM::Client.new(stub_responses: true)
        iam_client.stub_responses(:create_policy)
        iam_client.stub_responses(:create_user)
        iam_client.stub_responses(:attach_user_policy)
        iam_client.stub_responses(:create_access_key, access_key: {access_key_id: "access-key", secret_access_key: "secret-key", user_name: "username", status: "Active"})

        location_credential = nx.postgres_timeline.location.location_credential_aws
        expect(location_credential).to receive(:iam_client).and_return(iam_client).at_least(:once)
        expect(location_credential).to receive(:aws_iam_account_id).and_return("123456789012").at_least(:once)
        expect(nx.postgres_timeline.leader).to be_nil

        expect { nx.start }.to hop("setup_bucket")

        postgres_timeline.reload
        expect(postgres_timeline.access_key).to eq("access-key")
        expect(postgres_timeline.secret_key).to eq("secret-key")
      end
    end

    describe "when blob storage is gcp gcs" do
      it "skips setup_blob_storage and hops to setup_bucket" do
        gcp_location = create_gcp_location
        postgres_timeline.update(location_id: gcp_location.id)

        expect(nx.postgres_timeline).to receive(:setup_blob_storage).and_call_original
        expect { nx.start }.to hop("setup_bucket")
      end
    end

    it "hops without creating bucket if blob storage is not configured" do
      # No minio cluster created, so blob_storage is nil
      expect(nx.postgres_timeline).not_to receive(:setup_blob_storage)
      expect { nx.start }.to hop("wait_leader")
    end
  end

  describe "#setup_bucket" do
    it "hops to wait_leader if bucket is created" do
      create_minio_cluster
      blob_storage_client = mock_minio_client
      expect(blob_storage_client).to receive(:create_bucket)
      expect(blob_storage_client).to receive(:set_lifecycle_policy)
      expect { nx.setup_bucket }.to hop("wait_leader")
    end

    it "attach policy to role when vm has iam_role" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
      aws_location = create_aws_location
      postgres_timeline.update(location_id: aws_location.id)

      iam_client = Aws::IAM::Client.new(stub_responses: true)
      iam_client.stub_responses(:create_policy, {policy: {arn: "policy-arn"}})
      expect(postgres_timeline.location.location_credential_aws).to receive(:iam_client).and_return(iam_client).at_least(:once)

      postgres_timeline.setup_blob_storage
    end

    it "naps if aws and the key is not available" do
      aws_location = create_aws_location
      postgres_timeline.update(location_id: aws_location.id, access_key: "not-access-key")

      iam_client = Aws::IAM::Client.new(stub_responses: true)
      iam_client.stub_responses(:list_access_keys, access_key_metadata: [{access_key_id: "access-key"}])
      expect(nx.postgres_timeline.location.location_credential_aws).to receive(:iam_client).and_return(iam_client).at_least(:once)

      expect { nx.setup_bucket }.to nap(1)
    end

    it "hops to wait_leader if aws and the key is available" do
      aws_location = create_aws_location
      postgres_timeline.update(location_id: aws_location.id)

      iam_client = Aws::IAM::Client.new(stub_responses: true)
      iam_client.stub_responses(:list_access_keys, access_key_metadata: [{access_key_id: "dummy-access-key"}])
      expect(nx.postgres_timeline.location.location_credential_aws).to receive(:iam_client).and_return(iam_client).at_least(:once)

      s3_client = Aws::S3::Client.new(stub_responses: true)
      s3_client.stub_responses(:create_bucket)
      s3_client.stub_responses(:put_bucket_lifecycle_configuration)
      expect(nx.postgres_timeline).to receive(:blob_storage_client).and_return(s3_client).at_least(:once)

      expect { nx.setup_bucket }.to hop("wait_leader")
    end
  end

  describe "#wait_leader" do
    it "naps if leader not ready" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline)

      expect { nx.wait_leader }.to nap(5)
    end

    it "hops if leader is ready and wal-g credentials work" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      server = create_postgres_server(resource:, timeline: postgres_timeline)
      server.strand.update(label: "wait")
      expect(nx.postgres_timeline.leader.vm.sshable).to receive(:_cmd).with("sudo -u postgres /usr/bin/wal-g st check read --config /etc/postgresql/wal-g.env")

      expect { nx.wait_leader }.to hop("wait")
    end

    it "naps if leader is in wait but wal-g credentials haven't propagated yet" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      server = create_postgres_server(resource:, timeline: postgres_timeline)
      server.strand.update(label: "wait")
      expect(nx.postgres_timeline.leader.vm.sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("cmd", "", "denied", 1, nil))

      expect { nx.wait_leader }.to nap(5)
    end

    it "hops to wait so the GC can run when no server references the timeline (orphaned)" do
      expect(PostgresServer[timeline_id: postgres_timeline.id]).to be_nil

      expect { nx.wait_leader }.to hop("wait")
    end

    it "still naps while leaderless if a non-leader (fetch) server references the timeline" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline, is_representative: false)
      expect(nx.postgres_timeline.leader).to be_nil
      expect(PostgresServer[timeline_id: postgres_timeline.id]).not_to be_nil

      expect { nx.wait_leader }.to nap(5)
    end

    it "lets a leaderless, backup-less, old timeline reach self-destruct through wait_leader" do
      create_minio_cluster
      mock_minio_client(list_objects: [])
      expect(PostgresServer[timeline_id: postgres_timeline.id]).to be_nil

      expect { nx.wait_leader }.to hop("wait")
      expect { nx.wait }.to nap(20 * 60)
      nx.unreferenced_since -= 11 * 24 * 60 * 60
      expect { nx.wait }.to hop("destroy")
    end
  end

  describe "#wait" do
    it "self-destructs if there's no leader, no backups and the timeline is old enough" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      server = create_postgres_server(resource:, timeline: postgres_timeline)
      server.strand.update(label: "wait")
      server.destroy

      mock_minio_client(list_objects: [])

      expect { nx.wait }.to nap(20 * 60)
      nx.unreferenced_since -= 11 * 24 * 60 * 60

      expect(Clog).to receive(:emit).with(/Self-destructing timeline/, postgres_timeline)
      expect { nx.wait }.to hop("destroy")
    end

    ["Connection refused", "The specified bucket does not exist"].each do |error|
      it "does not self-destruct if backups cannot be listed: #{error}" do
        create_minio_cluster
        postgres_timeline.update(created_at: Time.now - 100 * 24 * 60 * 60)
        refresh_frame(nx, new_values: {"unreferenced_since" => Time.now.to_i - 100 * 24 * 60 * 60})
        client = mock_minio_client
        expect(client).to receive(:list_objects).and_raise(RuntimeError.new(error)).at_least(:once)

        nx.before_run
        expect { nx.wait }.to nap(20 * 60)
      end
    end

    it "does not self-destruct while a backup remains" do
      create_minio_cluster
      refresh_frame(nx, new_values: {"unreferenced_since" => Time.now.to_i - 100 * 24 * 60 * 60})
      mock_minio_client(list_objects: [backup_fixture(days_ago: 1)])

      expect { nx.wait }.to nap(20 * 60)
    end

    it "counts the days without a server from when the last one went away, not from creation" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      server = create_postgres_server(resource:, timeline: postgres_timeline, timeline_access: "fetch")
      postgres_timeline.update(created_at: Time.now - 100 * 24 * 60 * 60)
      refresh_frame(nx, new_values: {"unreferenced_since" => Time.now.to_i - 100 * 24 * 60 * 60})

      expect { nx.wait }.to nap(20 * 60)
      expect(nx.unreferenced_since).to be_nil
      expect { nx.wait }.to nap(20 * 60)

      server.destroy
      expect { nx.wait }.to nap(20 * 60)
      expect(nx.unreferenced_since).to be_within(5).of(Time.now.to_i)
    end

    it "hops to take_backup if backup is needed" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")

      expect(nx.postgres_timeline.leader.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted")

      expect { nx.wait }.to hop("take_backup")
    end

    it "naps if there is nothing to do" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(latest_backup_started_at: Time.now)

      expect { nx.wait }.to nap(20 * 60)
    end

    it "decrements and refreshes the blob storage policy when refresh_blob_storage_policy is set" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(latest_backup_started_at: Time.now)
      nx.incr_refresh_blob_storage_policy

      expect(nx.postgres_timeline).to receive(:refresh_blob_storage_policy)

      expect { nx.wait }.to nap(20 * 60)
      expect(Semaphore.where(strand_id: postgres_timeline.id, name: "refresh_blob_storage_policy").count).to eq(0)
    end

    it "decrements, reapplies the lifecycle policy and clears the cached earliest backup when refresh_lifecycle_policy is set" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(latest_backup_started_at: Time.now, cached_earliest_backup_at: Time.now - 3600)
      nx.incr_refresh_lifecycle_policy

      client = mock_minio_client
      expect(client).to receive(:set_lifecycle_policy).with(postgres_timeline.ubid, postgres_timeline.ubid, PostgresTimeline::BACKUP_BUCKET_EXPIRATION_DAYS)

      expect { nx.wait }.to nap(20 * 60)
      expect(Semaphore.where(strand_id: postgres_timeline.id, name: "refresh_lifecycle_policy").count).to eq(0)
      expect(postgres_timeline.reload.cached_earliest_backup_at).to be_nil
    end

    it "skips the lifecycle policy without blob storage when refresh_lifecycle_policy is set" do
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(latest_backup_started_at: Time.now, cached_earliest_backup_at: Time.now - 3600)
      nx.incr_refresh_lifecycle_policy

      expect(nx.postgres_timeline.blob_storage).to be_nil
      expect(Minio::Client).not_to receive(:new)

      expect { nx.wait }.to nap(20 * 60)
      expect(Semaphore.where(strand_id: postgres_timeline.id, name: "refresh_lifecycle_policy").count).to eq(0)
      expect(postgres_timeline.reload.cached_earliest_backup_at).to be_nil
    end
  end

  describe "#before_run" do
    it "skips check if timeline is within the grace period" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")

      nx.before_run
      expect(Page.count).to eq(0)
    end

    it "creates a warning missing backup page if last completed backup is between 2 and 3 days old" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(created_at: Time.now - 3 * 24 * 60 * 60)

      backup = backup_fixture(days_ago: 2.5)
      mock_minio_client(list_objects: [backup])

      nx.before_run
      expect(Page.count).to eq(1)
      page = Page.first
      expect(page.severity).to eq("warning")
      expect(page.resource_id).to eq(postgres_timeline.id)
    end

    [[7.5, nil], [8.5, "warning"], [9.5, "error"]].each do |days_ago, severity|
      it "pages #{severity.inspect} for a 7 day period when the last backup is #{days_ago} days old" do
        create_minio_cluster
        resource = create_postgres_resource(project:, location_id:)
        create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
        postgres_timeline.update(created_at: Time.now - 20 * 24 * 60 * 60, backup_period_hours: 168, backup_retention_days: 15)
        mock_minio_client(list_objects: [backup_fixture(days_ago:)])

        nx.before_run
        expect(Page.select_map(:severity)).to eq(severity ? [severity] : [])
      end
    end

    it "escalates to an error missing backup page if last completed backup is older than 3 days" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(created_at: Time.now - 4 * 24 * 60 * 60)

      backup = backup_fixture(days_ago: 4)
      mock_minio_client(list_objects: [backup])

      nx.before_run
      expect(Page.count).to eq(1)
      expect(Page.first.severity).to eq("error")
    end

    it "resolves the missing page if last completed backup is more recent than 2 days" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(created_at: Time.now - 7 * 60 * 60)

      backup = backup_fixture(days_ago: 1)
      mock_minio_client(list_objects: [backup])

      page = Page.create(tag: Page.generate_tag(["MissingBackup", postgres_timeline.id]), summary: "Missing backup")
      Strand.create_with_id(page, prog: "PageNexus", label: "wait")

      nx.before_run
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "pages about the listing, not about missing backups, while backups cannot be listed" do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      postgres_timeline.update(created_at: Time.now - 7 * 60 * 60)
      client = mock_minio_client
      expect(client).to receive(:list_objects).and_raise(RuntimeError.new("Connection refused"))
      expect(client).to receive(:list_objects).and_return([backup_fixture(days_ago: 1)])

      nx.before_run
      expect(Page.select_map([:tag, :severity])).to eq([["BackupListingFailed-#{postgres_timeline.id}", "warning"]])

      nx.before_run
      expect(Semaphore.where(strand_id: Page.first.id, name: "resolve").count).to eq(1)
    end

    it "does not page about the listing if there is no leader" do
      create_minio_cluster
      postgres_timeline.update(created_at: Time.now - 3 * 24 * 60 * 60)
      client = mock_minio_client
      expect(client).to receive(:list_objects).and_raise(RuntimeError.new("Connection refused"))

      nx.before_run
      expect(Page.count).to eq(0)
    end

    it "does not create a page if there is no leader" do
      create_minio_cluster
      postgres_timeline.update(created_at: Time.now - 3 * 24 * 60 * 60)
      mock_minio_client(list_objects: [])

      nx.before_run
      expect(Page.count).to eq(0)
    end
  end

  describe "#take_backup" do
    let(:minio_cluster) { create_minio_cluster }
    let(:resource) { create_postgres_resource(project:, location_id:) }
    let(:server) { create_postgres_server(resource:, timeline: postgres_timeline).tap { it.strand.update(label: "wait") } }

    before do
      minio_cluster
      server
    end

    it "registers no deadline when the timeline does not back up on standbys" do
      expect(nx.postgres_timeline.leader.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("InProgress")

      expect { nx.take_backup }.to nap(60)
      expect(nx.deadline_at).to be_nil
    end

    it "pages if the backup does not finish within 6 hours, without extending the deadline on retries" do
      postgres_timeline.update(backup_from_standby: true)
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("InProgress").twice

      expect { nx.take_backup }.to nap(60)
      first_deadline = nx.deadline_at
      expect([nx.deadline_target, nx.deadline_message]).to eq(["wait", "finish postgres backup"])
      expect(Time.parse(first_deadline)).to be_within(60).of(Time.now + 6 * 60 * 60)

      expect { nx.take_backup }.to nap(60)
      expect(nx.deadline_at).to eq(first_deadline)
    end

    it "hops to wait if there is no leader" do
      server.destroy
      expect { nx.take_backup }.to hop("wait")
    end

    it "cleans up and hops to wait if the backup is successful" do
      postgres_timeline.incr_take_backup_for_converge
      postgres_timeline.update(backup_inprogress_server_id: server.id)
      sshable = nx.postgres_timeline.backup_inprogress_server.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Succeeded").ordered
      mock_minio_client(list_objects: [])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered

      expect { nx.take_backup }.to hop("wait")
      expect(postgres_timeline.take_backup_for_converge_set?(cached: false)).to be(false)
      expect(postgres_timeline.reload.backup_inprogress_server_id).to be_nil
    end

    it "keeps the backup server and its unit when the clean fails, so the check repeats there" do
      postgres_timeline.update(backup_inprogress_server_id: server.id)
      sshable = nx.postgres_timeline.backup_inprogress_server.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Succeeded").ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").and_raise(Sshable::SshError.new("clean", "", "", 1, nil)).ordered

      expect {
        DB.transaction(savepoint: true) { nx.take_backup }
      }.to raise_error(Sshable::SshError)
      expect(postgres_timeline.reload.backup_inprogress_server_id).to eq(server.id)
    end

    it "naps if a backup is already in progress" do
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("InProgress")

      expect { nx.take_backup }.to nap(60)
    end

    it "starts the backup, records its size, and naps when the unit has not started" do
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted").ordered
      expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return((200 * 1024 * 1024).to_s).ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18 25", {log: true, stdin: nil}).ordered

      expect(Clog).to receive(:emit).with("Started postgres backup", [instance_of(PostgresTimeline), {backup_server: server.ubid, backup_from_standby: false}]).and_call_original

      expect { nx.take_backup }.to nap(60)
      expect(postgres_timeline.reload.latest_backup_started_at).not_to be_nil
      expect(postgres_timeline.latest_backup_size_in_gib).to eq(200)
      expect(postgres_timeline.backup_inprogress_server_id).to eq(server.id)
    end

    it "checks the leader instead of a backup server recycled as unavailable" do
      dead = create_postgres_server(resource:, timeline: postgres_timeline, is_representative: false)
      dead.incr_recycle_unavailable_server
      postgres_timeline.update(backup_inprogress_server_id: dead.id)
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("InProgress")

      expect { nx.take_backup }.to nap(60)
    end

    it "checks the leader when the server that ran the last backup is gone" do
      postgres_timeline.update(backup_inprogress_server_id: PostgresServer.generate_uuid)
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("InProgress")

      expect { nx.take_backup }.to nap(60)
    end

    context "when the timeline opts into backups from standby" do
      let(:standby) { create_postgres_server(resource:, timeline: postgres_timeline, is_representative: false).tap { it.strand.update(label: "wait") } }
      let(:leader_sshable) { nx.postgres_timeline.leader.vm.sshable }

      def record_lsn(server, lsn)
        DB[:postgres_lsn_monitor].insert(postgres_server_id: server.id, last_known_lsn: lsn)
      end

      def cached_standby
        nx.postgres_timeline.leader.resource.servers.find { it.id == standby.id }
      end

      def expect_backup_started_on_standby
        standby_sshable = cached_standby.vm.sshable
        expect(standby_sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return((100 * 1024 * 1024).to_s)
        expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup-standby 18 25", {log: true, stdin: nil})
        standby_sshable
      end

      before do
        postgres_timeline.update(backup_from_standby: true)
        record_lsn(server, "1/0")
      end

      it "starts the backup on a caught-up standby" do
        record_lsn(standby, "1/0")
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted")
        expect_backup_started_on_standby
        expect(Clog).to receive(:emit).with("Started postgres backup", [instance_of(PostgresTimeline), {backup_server: standby.ubid, backup_from_standby: true}]).and_call_original

        expect { nx.take_backup }.to nap(60)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to eq(standby.id)
        expect(postgres_timeline.latest_backup_size_in_gib).to eq(100)
      end

      it "waits instead of starting a backup while the primary is fenced" do
        record_lsn(standby, "1/0")
        server.incr_fence
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted")

        expect { nx.take_backup }.to nap(60)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to be_nil
      end

      it "retries a failed backup on the standby" do
        record_lsn(standby, "1/0")
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Failed")
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup")
        expect_backup_started_on_standby

        expect { nx.take_backup }.to nap(60)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to eq(standby.id)
      end

      it "retries on the primary when a failover cut the backup short and the surviving standby is still re-syncing" do
        record_lsn(standby, "1/0")
        standby.update(synchronization_status: "catching_up")
        standby.strand.update(label: "wait_catch_up")
        postgres_timeline.update(backup_inprogress_server_id: PostgresServer.generate_uuid)
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted").ordered
        expect(leader_sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return("0").ordered
        expect(leader_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18 25", {log: true, stdin: nil}).ordered
        expect(Clog).to receive(:emit).with("Started postgres backup", [instance_of(PostgresTimeline), {backup_server: server.ubid, backup_from_standby: false}]).and_call_original

        expect { nx.take_backup }.to nap(60)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to eq(server.id)
      end

      it "starts the backup on the leader when the standby lags" do
        record_lsn(standby, "0/0")
        sshable = nx.postgres_timeline.leader.vm.sshable
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Failed").ordered
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered
        expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return("0").ordered
        expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18 25", {log: true, stdin: nil}).ordered

        expect { nx.take_backup }.to nap(60)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to eq(server.id)
      end

      it "checks and cleans the backup unit on the standby that ran the last backup" do
        postgres_timeline.update(backup_inprogress_server_id: standby.id)
        postgres_timeline.incr_take_backup_for_converge
        standby_sshable = nx.postgres_timeline.backup_inprogress_server.vm.sshable
        expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Succeeded").ordered
        expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered

        expect { nx.take_backup }.to hop("wait")
        expect(postgres_timeline.take_backup_for_converge_set?(cached: false)).to be(false)
        expect(postgres_timeline.reload.backup_inprogress_server_id).to be_nil
      end
    end

    it "runs the backup at idle cpu priority on image families that support it" do
      server.update(image_family: "ubuntu-2604")
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted").ordered
      expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return((200 * 1024 * 1024).to_s).ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18 idle", {log: true, stdin: nil}).ordered

      expect { nx.take_backup }.to nap(60)
    end

    it "passes cpu.weight to take-backup when the optimized backup config is disabled" do
      sshable = nx.postgres_timeline.leader.vm.sshable
      allow(nx.postgres_timeline).to receive(:walg_optimized_config_enabled?).and_return(false)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted").ordered
      expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return((200 * 1024 * 1024).to_s).ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18", {log: true, stdin: nil}).ordered

      expect { nx.take_backup }.to nap(60)
    end

    it "cleans the failed unit and retries when the previous backup failed" do
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Failed").ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered
      expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return("0").ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run take_postgres_backup sudo postgres/bin/take-backup 18 25", {log: true, stdin: nil}).ordered

      expect { nx.take_backup }.to nap(60)
    end

    it "raises and skips the run if data_disk_usage fails" do
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("NotStarted").ordered
      expect(sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_raise(RuntimeError, "ssh failure").ordered

      expect { nx.take_backup }.to raise_error(RuntimeError, "ssh failure")
      expect(postgres_timeline.reload.latest_backup_size_in_gib).to be_nil
    end
  end

  describe "#destroy" do
    it "completes destroy even if dns zone and blob_storage are not configured" do
      # No minio cluster, so blob_storage is nil
      expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
      expect(postgres_timeline).not_to exist
    end

    it "resolves timeline-keyed pages so they do not orphan after the timeline is gone" do
      pages = [
        Prog::PageNexus.assemble("Missing backup at #{postgres_timeline}!", ["MissingBackup", postgres_timeline.id], postgres_timeline.ubid, resource_id: postgres_timeline.id).subject,
        Prog::PageNexus.assemble("#{postgres_timeline.ubid} has an expired deadline!", ["Deadline", postgres_timeline.id, "Postgres::PostgresTimelineNexus", "wait"], postgres_timeline.ubid, resource_id: postgres_timeline.id).subject,
      ]
      other_timeline = create_postgres_timeline(location_id:)
      decoy = Prog::PageNexus.assemble("Missing backup at #{other_timeline}!", ["MissingBackup", other_timeline.id], other_timeline.ubid, resource_id: other_timeline.id).subject

      expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})

      pages.each do |page|
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
      expect(Semaphore.where(strand_id: decoy.id, name: "resolve").count).to eq(0)
    end

    it "resolves a page that predates resource_id and carries the timeline id only in its tag" do
      legacy = Page.create(tag: Page.generate_tag(["MissingBackup", postgres_timeline.id]))
      Strand.create_with_id(legacy, prog: "PageNexus", label: "wait")

      expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})

      expect(Semaphore.where(strand_id: legacy.id, name: "resolve").count).to eq(1)
    end

    describe "when blob storage is minio" do
      it "destroys blob storage and postgres timeline" do
        minio_cluster = create_minio_cluster
        admin_client = mock_admin_minio_client(minio_cluster)

        expect(admin_client).to receive(:admin_remove_user).with(postgres_timeline.access_key).and_return(200)
        expect(admin_client).to receive(:admin_policy_remove).with(postgres_timeline.ubid).and_return(200)

        expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
        expect(postgres_timeline).not_to exist
      end
    end

    describe "when blob storage is aws s3" do
      let(:aws_location) { create_aws_location }
      let(:s3_client) { Aws::S3::Client.new(stub_responses: true) }

      before do
        postgres_timeline.update(location_id: aws_location.id)
        allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
        allow(Aws::IAM::Client).to receive(:new).and_return(Aws::IAM::Client.new(stub_responses: true))
        sts_client = Aws::STS::Client.new(stub_responses: true)
        sts_client.stub_responses(:get_caller_identity, account: "123456789012")
        allow(Aws::STS::Client).to receive(:new).and_return(sts_client)
      end

      it "empties and deletes the bucket, then destroys blob storage and timeline" do
        s3_client.stub_responses(:list_objects_v2, {contents: [{key: "basebackups_005/backup"}]}, {contents: []})

        expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
        expect(postgres_timeline).not_to exist
      end

      it "ignores a missing bucket (NoSuchBucket) during teardown" do
        s3_client.stub_responses(:list_objects_v2, "NoSuchBucket")

        expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
        expect(postgres_timeline).not_to exist
      end
    end

    describe "when blob storage is gcp gcs" do
      let(:iam_service) { instance_double(Google::Apis::IamV1::IamService) }

      it "deletes bucket contents and bucket then destroys timeline" do
        gcp_location = create_gcp_location
        postgres_timeline.update(location_id: gcp_location.id)
        gcp_credential = gcp_location.location_credential_gcp
        expect(gcp_credential).to receive(:iam_client).and_return(iam_service)

        file1 = instance_double(Google::Cloud::Storage::File)
        file2 = instance_double(Google::Cloud::Storage::File)
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        storage_client = instance_double(Google::Cloud::Storage::Project)

        expect(nx.postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(nx.postgres_timeline.location).to receive(:location_credential_gcp).and_return(gcp_credential)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).to receive(:files).and_return([file1, file2])
        expect(file1).to receive(:delete)
        expect(file2).to receive(:delete)
        expect(bucket).to receive(:delete)

        expect(iam_service).to receive(:delete_project_service_account).with(
          "projects/-/serviceAccounts/#{postgres_timeline.access_key}",
        )

        expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
        expect(postgres_timeline).not_to exist
      end

      it "handles missing bucket gracefully" do
        gcp_location = create_gcp_location
        postgres_timeline.update(location_id: gcp_location.id)
        gcp_credential = gcp_location.location_credential_gcp
        expect(gcp_credential).to receive(:iam_client).and_return(iam_service)

        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(nx.postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(nx.postgres_timeline.location).to receive(:location_credential_gcp).and_return(gcp_credential)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(iam_service).to receive(:delete_project_service_account)

        expect { nx.destroy }.to exit({"msg" => "postgres timeline is deleted"})
        expect(postgres_timeline).not_to exist
      end
    end
  end

  describe "latest completed backup reference" do
    def sentinel(name, days_ago, size: 392)
      Struct.new(:key, :last_modified, :size).new("basebackups_005/#{name}_backup_stop_sentinel.json", Time.now - days_ago * 24 * 60 * 60, size)
    end

    before do
      create_minio_cluster
      resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource:, timeline: postgres_timeline).strand.update(label: "wait")
      # Older than 6 hours, so before_run lists the bucket and memoizes it.
      postgres_timeline.update(created_at: Time.now - 7 * 60 * 60)
    end

    it "re-lists the bucket so a sentinel that landed after before_run is not missed" do
      older = sentinel("base_00000003000000BD00000024", 1)
      newest = sentinel("base_00000004000000C2000000C6", 0)
      client = mock_minio_client
      allow(client).to receive(:list_objects).and_return([older], [older, newest])
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Succeeded").ordered
      expect(client).to receive(:get_object).with(postgres_timeline.ubid, newest.key).and_return('{"LSN":836545544232}').ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered

      nx.before_run

      expect { nx.take_backup }.to hop("wait")
      expect(postgres_timeline.reload.latest_backup_lsn).to eq("C2/C6000028")
    end

    it "leaves an existing reference alone when the store reports no backups" do
      postgres_timeline.update(latest_backup_lsn: "C2/C6000028")
      mock_minio_client(list_objects: [])
      sshable = nx.postgres_timeline.leader.vm.sshable
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check take_postgres_backup").and_return("Succeeded").ordered
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean take_postgres_backup").ordered

      expect { nx.take_backup }.to hop("wait")
      expect(postgres_timeline.reload.latest_backup_lsn).to eq("C2/C6000028")
    end
  end
end

# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe PostgresTimeline do
  subject(:postgres_timeline) {
    described_class.create(
      access_key: "test-sa@test-project.iam.gserviceaccount.com",
      secret_key: '{"type":"service_account"}',
      location_id: location.id,
    )
  }

  let(:location) {
    Location.create(
      name: "us-central1",
      display_name: "GCP us-central1",
      ui_name: "GCP US Central 1",
      visible: false,
      provider: "gcp",
    )
  }

  let(:location_credential_gcp) {
    LocationCredentialGcp.create_with_id(location,
      project_id: "test-project",
      service_account_email: "test@test-project.iam.gserviceaccount.com",
      credentials_json: '{"type":"service_account","project_id":"test-project"}')
  }

  before do
    location_credential_gcp
  end

  context "with GCP provider" do
    describe "#generate_walg_config" do
      it "returns GCS walg config with the credentials line when access_key is set" do
        walg_config = <<-WALG_CONF
WALG_GS_PREFIX=gs://#{postgres_timeline.ubid}
GOOGLE_APPLICATION_CREDENTIALS=/etc/postgresql/gcs-sa-key.json

PGHOST=/var/run/postgresql
PGDATA=/dat/17/data
        WALG_CONF

        expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).to eq(walg_config)
      end

      it "omits the credentials line when access_key is nil so WAL-G uses metadata-server ADC" do
        postgres_timeline.update(access_key: nil, secret_key: nil)
        walg_config = <<-WALG_CONF
WALG_GS_PREFIX=gs://#{postgres_timeline.ubid}

PGHOST=/var/run/postgresql
PGDATA=/dat/17/data
        WALG_CONF

        expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).to eq(walg_config)
      end

      it "appends the hardware-sized config on local-SSD instances when enabled" do
        allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
          resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: false, get_ff_postgres_walg_direct_io_disabled: false))))
        server = instance_double(PostgresServer, vm: instance_double(Vm, vcpus: 8, memory_gib: 32),
          storage_device_paths: ["/dev/nvme0n1", "/dev/nvme1n1"],
          resource: instance_double(PostgresResource, target_vm_size: "c4a-standard-lssd-8"))

        config = postgres_timeline.generate_walg_config(17, server)
        expect(config).to include("WALG_UPLOAD_DISK_CONCURRENCY=2")   # floor(8/4)
        expect(config).to include("WALG_DIRECT_IO=true")
        expect(config).to include("WALG_DIRECT_IO_BLOCK_COUNT=512")   # 2 local SSDs * 256
      end

      it "leaves stock config (no hardware knobs) when the server has no vm yet" do
        allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
          resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: nil))))

        expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer, vm: nil))).not_to include("WALG_UPLOAD_DISK_CONCURRENCY")
      end
    end

    describe "#walg_config_region" do
      it "returns the location name" do
        expect(postgres_timeline.walg_config_region).to eq("us-central1")
      end
    end

    describe "#blob_storage" do
      it "returns a GcsBlobStorage with the GCS endpoint URL" do
        bs = postgres_timeline.blob_storage
        expect(bs).to be_a(PostgresTimeline::GcsBlobStorage)
        expect(bs.url).to eq("https://storage.googleapis.com")
      end
    end

    describe "#blob_storage_client" do
      it "returns the storage client from the location credential" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        lcg = instance_double(LocationCredentialGcp, storage_client:)
        expect(postgres_timeline).to receive(:location).and_return(instance_double(Location, location_credential_gcp: lcg, name: "us-central1", provider_dispatcher_group_name: "gcp")).at_least(:once)
        expect(postgres_timeline.blob_storage_client).to eq(storage_client)
      end
    end

    describe "#get_object" do
      it "returns the downloaded body" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        file = instance_double(Google::Cloud::Storage::File)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid, skip_lookup: true).and_return(bucket)
        expect(bucket).to receive(:file).with("basebackups_005/x_backup_stop_sentinel.json", skip_lookup: true).and_return(file)
        expect(file).to receive(:download).and_return(StringIO.new("{}"))

        expect(postgres_timeline.get_object("basebackups_005/x_backup_stop_sentinel.json")).to eq("{}")
      end
    end

    describe "#list_objects" do
      it "returns wrapped GCS file objects with key and last_modified converted to Time" do
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)

        updated_datetime = Time.now
        file1 = instance_double(Google::Cloud::Storage::File, name: "basebackups_005/0001_backup_stop_sentinel.json", updated_at: updated_datetime, size: 392)
        file2 = instance_double(Google::Cloud::Storage::File, name: "basebackups_005/0002_data.tar", updated_at: updated_datetime, size: 392)
        file_list = instance_double(Google::Cloud::Storage::File::List, to_a: [file1, file2], token: nil)

        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).to receive(:files).with(prefix: "basebackups_005/", delimiter: nil).and_return(file_list)

        objects = postgres_timeline.list_objects("basebackups_005/")
        expect(objects.length).to eq(2)
        expect(objects.first.key).to eq("basebackups_005/0001_backup_stop_sentinel.json")
        expect(objects.first.last_modified).to be_a(Time)
        expect(objects.first.last_modified).to eq(updated_datetime.to_time)
      end

      it "returns empty array when bucket does not exist" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.list_objects("prefix/")).to eq([])
      end

      it "handles pagination with delimiter" do
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)

        file1 = instance_double(Google::Cloud::Storage::File, name: "file1", updated_at: Time.now, size: 392)
        file2 = instance_double(Google::Cloud::Storage::File, name: "file2", updated_at: Time.now, size: 392)
        page1 = instance_double(Google::Cloud::Storage::File::List, to_a: [file1], token: "next-page")
        page2 = instance_double(Google::Cloud::Storage::File::List, to_a: [file2], token: nil)

        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).to receive(:files).with(prefix: "prefix/", delimiter: "/").and_return(page1)
        expect(bucket).to receive(:files).with(prefix: "prefix/", delimiter: "/", token: "next-page").and_return(page2)

        objects = postgres_timeline.list_objects("prefix/", delimiter: "/")
        expect(objects.length).to eq(2)
        expect(objects.map(&:key)).to eq(["file1", "file2"])
      end

      it "handles pagination without delimiter" do
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)

        file1 = instance_double(Google::Cloud::Storage::File, name: "file1", updated_at: Time.now, size: 392)
        file2 = instance_double(Google::Cloud::Storage::File, name: "file2", updated_at: Time.now, size: 392)
        page1 = instance_double(Google::Cloud::Storage::File::List, to_a: [file1], token: "next-page")
        page2 = instance_double(Google::Cloud::Storage::File::List, to_a: [file2], token: nil)

        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).to receive(:files).with(prefix: "prefix/", delimiter: nil).and_return(page1)
        expect(bucket).to receive(:files).with(prefix: "prefix/", delimiter: nil, token: "next-page").and_return(page2)

        objects = postgres_timeline.list_objects("prefix/")
        expect(objects.length).to eq(2)
        expect(objects.map(&:key)).to eq(["file1", "file2"])
      end
    end

    describe "#create_bucket" do
      it "creates a GCS bucket with uniform bucket level access and ubicloud label" do
        expect(Config).to receive(:provider_resource_tag_value).and_return("12321")
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)

        expect(storage_client).to receive(:create_bucket).with(postgres_timeline.ubid, location: "us-central1").and_yield(
          instance_double(Google::Cloud::Storage::Bucket::Updater).tap do |b|
            expect(b).to receive(:uniform_bucket_level_access=).with(true)
            expect(b).to receive(:labels=).with({"ubicloud" => "12321"})
          end,
        )
        expect(Clog).to receive(:emit).with("GCP GCS bucket created", hash_including(gcp_gcs_bucket_created: postgres_timeline.ubid)).and_call_original

        postgres_timeline.create_bucket
      end

      it "ignores AlreadyExistsError but still emits so cleanup grep picks the bucket up" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:create_bucket).and_raise(Google::Cloud::AlreadyExistsError.new("already exists"))
        expect(Clog).to receive(:emit).with("GCP GCS bucket created", hash_including(gcp_gcs_bucket_created: postgres_timeline.ubid)).and_call_original

        postgres_timeline.create_bucket
      end
    end

    describe "#set_lifecycle_policy" do
      let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
      let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
      let(:lifecycle) { Google::Cloud::Storage::Bucket::Lifecycle.new.tap { it.add_delete_rule(age: 99) } }

      before do
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).to receive(:lifecycle).and_yield(lifecycle)
      end

      it "replaces existing lifecycle rules with a delete rule of backup_bucket_expiration_days" do
        postgres_timeline.update(backup_retention_days: 14)
        postgres_timeline.set_lifecycle_policy
        expect(lifecycle.map(&:age)).to eq([15])
      end

      it "honors expiration_days: override" do
        postgres_timeline.set_lifecycle_policy(expiration_days: 30)
        expect(lifecycle.map(&:age)).to eq([30])
      end
    end

    describe "#destroy_blob_storage" do
      it "deletes a batch of files and returns false while the bucket is not empty" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)

        file1 = instance_double(Google::Cloud::Storage::File)
        file2 = instance_double(Google::Cloud::Storage::File)
        expect(bucket).to receive(:files).with(max: described_class::OBJECT_STORAGE_DESTROY_BATCH_SIZE).and_return([file1, file2])
        expect(file1).to receive(:delete)
        expect(file2).to receive(:delete)
        expect(bucket).not_to receive(:delete)
        expect(postgres_timeline.location).not_to receive(:location_credential_gcp)

        expect(postgres_timeline.destroy_blob_storage).to be(false)
      end

      it "stops deleting files once the time budget is spent" do
        expect(postgres_timeline).to receive(:clock_time).and_return(0, 21)
        storage_client = instance_double(Google::Cloud::Storage::Project)
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)

        file = instance_double(Google::Cloud::Storage::File)
        expect(bucket).to receive(:files).with(max: described_class::OBJECT_STORAGE_DESTROY_BATCH_SIZE).and_return([file])
        expect(file).not_to receive(:delete)
        expect(bucket).not_to receive(:delete)

        expect(postgres_timeline.destroy_blob_storage).to be(false)
      end

      it "deletes the bucket and SA once the bucket is empty" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        iam_client = instance_double(Google::Apis::IamV1::IamService)
        bucket = instance_double(Google::Cloud::Storage::Bucket)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)

        expect(bucket).to receive(:files).with(max: described_class::OBJECT_STORAGE_DESTROY_BATCH_SIZE).and_return([])
        expect(bucket).to receive(:delete)

        expect(postgres_timeline.location).to receive(:location_credential_gcp).and_return(location_credential_gcp)
        expect(location_credential_gcp).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:delete_project_service_account).with(
          "projects/-/serviceAccounts/#{postgres_timeline.access_key}",
        )

        expect(postgres_timeline.destroy_blob_storage).to be(true)
      end

      it "handles missing bucket gracefully" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        iam_client = instance_double(Google::Apis::IamV1::IamService)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.location).to receive(:location_credential_gcp).and_return(location_credential_gcp)
        expect(location_credential_gcp).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:delete_project_service_account)

        expect(postgres_timeline.destroy_blob_storage).to be(true)
      end

      it "handles already-deleted SA gracefully" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        iam_client = instance_double(Google::Apis::IamV1::IamService)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.location).to receive(:location_credential_gcp).and_return(location_credential_gcp)
        expect(location_credential_gcp).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:delete_project_service_account)
          .and_raise(Google::Apis::ClientError.new("Not Found", status_code: 404))

        postgres_timeline.destroy_blob_storage
      end

      it "handles missing SA reported as 403 gracefully" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        iam_client = instance_double(Google::Apis::IamV1::IamService)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.location).to receive(:location_credential_gcp).and_return(location_credential_gcp)
        expect(location_credential_gcp).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:delete_project_service_account)
          .and_raise(Google::Apis::ClientError.new("permission denied", status_code: 403))

        postgres_timeline.destroy_blob_storage
      end

      it "re-raises non-403/404 ClientError during SA delete" do
        storage_client = instance_double(Google::Cloud::Storage::Project)
        iam_client = instance_double(Google::Apis::IamV1::IamService)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.location).to receive(:location_credential_gcp).and_return(location_credential_gcp)
        expect(location_credential_gcp).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:delete_project_service_account)
          .and_raise(Google::Apis::ClientError.new("internal error", status_code: 500))

        expect { postgres_timeline.destroy_blob_storage }
          .to raise_error(Google::Apis::ClientError, /internal error/)
      end

      it "skips SA deletion when access_key is nil" do
        postgres_timeline.update(access_key: nil)
        storage_client = instance_double(Google::Cloud::Storage::Project)
        expect(postgres_timeline).to receive(:blob_storage_client).and_return(storage_client)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.location).not_to receive(:location_credential_gcp)

        postgres_timeline.destroy_blob_storage
      end
    end

    describe "#setup_blob_storage" do
      it "is a no-op for GCP" do
        expect { postgres_timeline.setup_blob_storage }.not_to raise_error
      end
    end

    describe "#generate_blob_storage_credentials?" do
      it "returns false for GCP" do
        expect(postgres_timeline.generate_blob_storage_credentials?).to be false
      end
    end
  end
end

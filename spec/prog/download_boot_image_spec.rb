# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::DownloadBootImage do
  subject(:dbi) { described_class.new(st) }

  let(:st) {
    Strand.create(prog: "DownloadBootImage", label: "start", stack: [{"subject_id" => create_vm_host.id, "image_name" => "my-image", "custom_url" => "https://example.com/my-image.raw", "version" => "20230303"}])
  }

  let(:sshable) { dbi.sshable }
  let(:vm_host) { dbi.vm_host }

  describe ".sha256sum" do
    it "fails if image is unknown in production" do
      allow(Config).to receive(:production?).and_return(true)
      refresh_frame(dbi, new_values: {"version" => "20260101"})
      expect { dbi.sha256sum }.to raise_error RuntimeError, "Cannot download images without a SHA256 checksum in production"
    end

    it "allows to download unknown images in development" do
      allow(Config).to receive(:production?).and_return(false)
      refresh_frame(dbi, new_values: {"version" => "20260101"})
      expect(dbi.sha256sum).to be_nil
    end
  end

  describe "#start" do
    it "creates database record and hops" do
      expect { dbi.start }.to hop("download")
      expect(BootImage.where(vm_host_id: vm_host.id, name: "my-image", version: "20230303").count).to eq(1)
    end

    it "exits if image already exists" do
      BootImage.create_with_id(vm_host, vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 3)
      expect { dbi.start }.to exit({"msg" => "Image already exists on host"})
    end

    it "fails if image unknown" do
      refresh_frame(dbi, new_frame: {"subject_id" => vm_host.id, "image_name" => "my-image", "custom_url" => "https://example.com/my-image.raw"})
      expect { dbi.start }.to raise_error RuntimeError, "Unknown boot image: my-image"
    end

    it "resolves latest version when version is nil" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-noble", "version" => nil})
      expect { dbi.start }.to hop("download")
      bi = BootImage.first(vm_host_id: vm_host.id, name: "ubuntu-noble")
      expect(bi.version).to eq(described_class::BOOT_IMAGE_SHA256.dig("ubuntu-noble", vm_host.arch).keys.max)
    end
  end

  describe "#latest_boot_image_version" do
    it "returns the latest version for the image" do
      expect(dbi.latest_boot_image_version("ubuntu-noble")).to eq(described_class::BOOT_IMAGE_SHA256.dig("ubuntu-noble", vm_host.arch).keys.max)
    end

    it "fails for unknown images" do
      expect { dbi.latest_boot_image_version("unknown-image") }.to raise_error RuntimeError, "Unknown boot image: unknown-image"
    end

    [false, true].each do |is_e2e|
      it "excludes the pinned two-layer test image from the latest github version (e2e: #{is_e2e})" do
        allow(Config).to receive(:is_e2e).and_return(is_e2e)
        keys = described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2604", vm_host.arch).keys
        expect(keys).to include(VmStorageVolume::TWO_LAYER_IMAGE_VERSION)
        expect(dbi.latest_boot_image_version("github-ubuntu-2604")).not_to eq(VmStorageVolume::TWO_LAYER_IMAGE_VERSION)
      end
    end
  end

  describe "#url" do
    it "returns custom_url if it's provided" do
      expect(dbi.url).to eq("https://example.com/my-image.raw")
    end

    it "returns presigned URL if custom_url is not provided" do
      version = described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2204", vm_host.arch).keys.max
      refresh_frame(dbi, new_values: {"image_name" => "github-ubuntu-2204", "version" => version, "custom_url" => nil})
      expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, get_presigned_url: "https://minio.example.com/my-image.raw"))
      expect(dbi.url).to eq("https://minio.example.com/my-image.raw")
    end

    it "builds the blob-storage key for the metal postgres-ubuntu-2604 image" do
      vm_host.arch = "x64"
      version = described_class::BOOT_IMAGE_SHA256.dig("postgres-ubuntu-2604", "x64").keys.max
      refresh_frame(dbi, new_values: {"image_name" => "postgres-ubuntu-2604", "version" => nil, "custom_url" => nil})
      client = instance_double(Minio::Client)
      expect(Minio::Client).to receive(:new).and_return(client)
      expect(client).to receive(:get_presigned_url).with("GET", anything, "postgres-ubuntu-2604-x64-#{version}.raw", anything).and_return("https://minio.example.com/pg-2604.raw")
      expect(dbi.url).to eq("https://minio.example.com/pg-2604.raw")
    end

    it "returns URL for x64 ubuntu-resolute image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-resolute", "version" => "20260520", "custom_url" => nil})
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/resolute/release-20260520/ubuntu-26.04-server-cloudimg-amd64.img")
    end

    it "returns URL for arm64 ubuntu-resolute image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-resolute", "version" => "20260520", "custom_url" => nil})
      vm_host.arch = "arm64"
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/resolute/release-20260520/ubuntu-26.04-server-cloudimg-arm64.img")
    end

    it "returns URL for x64 ubuntu-noble image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-noble", "version" => "20240523.1", "custom_url" => nil})
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/noble/release-20240523.1/ubuntu-24.04-server-cloudimg-amd64.img")
    end

    it "returns URL for arm64 ubuntu-noble image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-noble", "version" => "20240523.1", "custom_url" => nil})
      vm_host.arch = "arm64"
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/noble/release-20240523.1/ubuntu-24.04-server-cloudimg-arm64.img")
    end

    it "returns URL for x64 ubuntu-jammy image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-jammy", "version" => "20240319", "custom_url" => nil})
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/jammy/release-20240319/ubuntu-22.04-server-cloudimg-amd64.img")
    end

    it "returns URL for arm64 ubuntu-jammy image" do
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-jammy", "version" => "20240319", "custom_url" => nil})
      vm_host.arch = "arm64"
      expect(dbi.url).to eq("https://cloud-images.ubuntu.com/releases/jammy/release-20240319/ubuntu-22.04-server-cloudimg-arm64.img")
    end

    it "returns URL for arm64 debian-13 image" do
      refresh_frame(dbi, new_values: {"image_name" => "debian-13", "version" => "20260601-2496", "custom_url" => nil})
      vm_host.arch = "arm64"
      expect(dbi.url).to eq("https://cloud.debian.org/images/cloud/trixie/20260601-2496/debian-13-genericcloud-arm64-20260601-2496.raw")
    end

    it "returns URL for x64 debian-13 image" do
      refresh_frame(dbi, new_values: {"image_name" => "debian-13", "version" => "20260601-2496", "custom_url" => nil})
      expect(dbi.url).to eq("https://cloud.debian.org/images/cloud/trixie/20260601-2496/debian-13-genericcloud-amd64-20260601-2496.raw")
    end

    it "returns URL for arm64 debian-12 image" do
      refresh_frame(dbi, new_values: {"image_name" => "debian-12", "version" => "20241004-1890", "custom_url" => nil})
      vm_host.arch = "arm64"
      expect(dbi.url).to eq("https://cloud.debian.org/images/cloud/bookworm/20241004-1890/debian-12-genericcloud-arm64-20241004-1890.raw")
    end

    it "returns URL for x64 debian-12 image" do
      refresh_frame(dbi, new_values: {"image_name" => "debian-12", "version" => "20241004-1890", "custom_url" => nil})
      expect(dbi.url).to eq("https://cloud.debian.org/images/cloud/bookworm/20241004-1890/debian-12-genericcloud-amd64-20241004-1890.raw")
    end

    it "returns URL for x64 almalinux-9 image" do
      refresh_frame(dbi, new_values: {"image_name" => "almalinux-9", "version" => "9.5-20241120", "custom_url" => nil})
      expect(dbi.url).to eq("https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-9.5-20241120.x86_64.qcow2")
    end

    it "returns URL for arm64 almalinux-9 image" do
      refresh_frame(dbi, new_values: {"image_name" => "almalinux-9", "version" => "9.5-20241120", "custom_url" => nil})
      vm_host.update(arch: "arm64")

      expect(dbi.url).to eq("https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/AlmaLinux-9-GenericCloud-9.5-20241120.aarch64.qcow2")
    end

    it "returns URL for x64 almalinux-10 image" do
      refresh_frame(dbi, new_values: {"image_name" => "almalinux-10", "version" => "10.2-20260526.0", "custom_url" => nil})
      expect(dbi.url).to eq("https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/AlmaLinux-10-GenericCloud-10.2-20260526.0.x86_64.qcow2")
    end

    it "returns URL for arm64 almalinux-10 image" do
      refresh_frame(dbi, new_values: {"image_name" => "almalinux-10", "version" => "10.2-20260526.0", "custom_url" => nil})
      vm_host.update(arch: "arm64")

      expect(dbi.url).to eq("https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/AlmaLinux-10-GenericCloud-10.2-20260526.0.aarch64.qcow2")
    end

    it "returns URL for ai model image" do
      refresh_frame(dbi, new_values: {"image_name" => "ai-model-test-model", "version" => "20240924.1.0", "custom_url" => nil})

      mcl = instance_double(Minio::Client)
      expect(Minio::Client).to receive(:new).and_return(mcl)
      expect(mcl).to receive(:get_presigned_url).with("GET", Config.ubicloud_images_bucket_name, "ai-model-test-model-20240924.1.0.raw", 60 * 60).and_return("https://minio.example.com/ubicloud-image/ai-model-test-model-20240924.1.0.raw")
      expect(dbi.url).to eq("https://minio.example.com/ubicloud-image/ai-model-test-model-20240924.1.0.raw")
    end

    it "fails if image name is unknown" do
      refresh_frame(dbi, new_values: {"image_name" => "unknown", "version" => "20240924.1.0", "custom_url" => nil})
      expect { dbi.url }.to raise_error RuntimeError, "Unknown image name: unknown"
    end
  end

  describe "#download" do
    it "starts to download image if it's not started yet" do
      params_json = {
        "image_name" => "my-image",
        "url" => "https://example.com/my-image.raw",
        "version" => "20230303",
        "sha256sum" => nil,
        "certs" => nil,
        "use_htcat" => false,
      }.to_json
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer 'host/bin/download-boot-image' download_my-image_20230303", stdin: params_json)
      expect { dbi.download }.to nap(15)
    end

    it "pops early when not started and cancel semaphore is set" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 3)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("NotStarted")
      dbi.incr_cancel
      expect { dbi.download }.to exit({"msg" => "operation cancelled"})
      expect(bi.exists?).to be false
    end

    it "generates MinIO presigned URL for github-runners images if a custom_url not provided" do
      version = described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2204", vm_host.arch).keys.max
      params_json = {
        "image_name" => "github-ubuntu-2204",
        "url" => "https://minio.example.com/my-image.raw",
        "version" => version,
        "sha256sum" => described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2204", vm_host.arch, version),
        "certs" => "certs",
        "use_htcat" => false,
      }.to_json
      refresh_frame(dbi, new_values: {"image_name" => "github-ubuntu-2204", "version" => version, "custom_url" => nil})
      expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, get_presigned_url: "https://minio.example.com/my-image.raw"))
      expect(Config).to receive(:ubicloud_images_blob_storage_certs).and_return("certs").at_least(:once)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_github-ubuntu-2204_#{version}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer 'host/bin/download-boot-image' download_github-ubuntu-2204_#{version}", stdin: params_json)
      expect { dbi.download }.to nap(15)
    end

    it "fetches the ember images from the images bucket, under the key the ember workflow uploads" do
      allow(Config).to receive_messages(ubicloud_images_r2_bucket_name: "images-bucket", ubicloud_images_blob_storage_certs: nil)
      url_presigner = instance_double(Aws::S3::Presigner)
      s3_client = instance_double(Aws::S3::Client)
      allow(Aws::S3::Presigner).to receive(:new).with(client: s3_client).and_return(url_presigner)
      allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
      %w[postgres-cell-root-18 postgres-cell-pgdata-18].each do |image_name|
        refresh_frame(dbi, new_values: {"image_name" => image_name, "version" => nil, "custom_url" => nil, "download_r2" => true})
        dbi.instance_variable_set(:@url, nil)
        dbi.instance_variable_set(:@version, nil)
        expect(url_presigner).to receive(:presigned_url)
          .with(:get_object, hash_including(key: "#{image_name}-x64-20260925.1.0.raw")).and_return("https://r2.example.com/x.raw")
        expect(dbi.url).to eq("https://r2.example.com/x.raw")
      end
    end

    it "generates R2 presigned URL for github-runners images if a custom_url not provided" do
      version = described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2204", vm_host.arch).keys.max
      allow(Config).to receive_messages(ubicloud_images_r2_bucket_name: "images-bucket", ubicloud_images_blob_storage_certs: nil)
      url_presigner = instance_double(Aws::S3::Presigner)
      s3_client = instance_double(Aws::S3::Client)
      allow(Aws::S3::Presigner).to receive(:new).with(client: s3_client).and_return(url_presigner)
      allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
      expect(url_presigner).to receive(:presigned_url).with(:get_object, hash_including(bucket: "images-bucket", key: "github-ubuntu-2204-x64-#{version}.raw")).and_return("https://r2.example.com/my-image.raw")
      params_json = {
        "image_name" => "github-ubuntu-2204",
        "url" => "https://r2.example.com/my-image.raw",
        "version" => version,
        "sha256sum" => described_class::BOOT_IMAGE_SHA256.dig("github-ubuntu-2204", vm_host.arch, version),
        "certs" => nil,
        "use_htcat" => true,
      }.to_json
      refresh_frame(dbi, new_values: {"image_name" => "github-ubuntu-2204", "version" => version, "custom_url" => nil, "download_r2" => true})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_github-ubuntu-2204_#{version}").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer 'host/bin/download-boot-image' download_github-ubuntu-2204_#{version}", stdin: params_json)
      expect { dbi.download }.to nap(15)
    end

    it "pops early when failed and cancel semaphore is set" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 3)
      refresh_frame(dbi, new_values: {"restarted" => 10})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("Failed")
      expect(Clog).to receive(:emit).with("Failed to download boot image", instance_of(Hash)).and_call_original
      dbi.incr_cancel
      expect { dbi.download }.to exit({"msg" => "operation cancelled"})
      expect(bi.exists?).to be false
    end

    it "retries downloading images if failed less than 10 times" do
      expect(sshable).to receive(:_cmd).with("cat var/log/download_my-image_20230303.stderr || true")
      expect(sshable).to receive(:_cmd).with("cat var/log/download_my-image_20230303.stdout || true")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("Failed")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --clean download_my-image_20230303")
      expect { dbi.download }.to nap(15)
        .and change { dbi.strand.stack.first["restarted"] }.from(nil).to(1)
    end

    it "waits manual intervention if failed more than 10 times" do
      BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 75)
      refresh_frame(dbi, new_values: {"restarted" => 10})
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("Failed")
      expect(Clog).to receive(:emit).with("Failed to download boot image", instance_of(Hash)).and_call_original
      expect { dbi.download }.to nap(15)
    end

    it "updates current size while the download is in progress" do
      BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 0)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("InProgress")
      expect(sshable).to receive(:_cmd).with("stat -c %s /var/storage/images/my-image-20230303.raw.tmp").and_return("2361393152")
      expect { dbi.download }.to nap(15)
        .and change { dbi.strand.stack.first["current_size_gib"] }.from(nil).to(3)
    end

    it "naps if unknown state" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("Unknown")
      expect { dbi.download }.to nap(15)
    end

    it "hops if it's succeeded" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --check download_my-image_20230303").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer --clean download_my-image_20230303")
      expect { dbi.download }.to hop("update_available_storage_space")
    end
  end

  describe "#update_available_storage_space" do
    it "pops early and removes the downloaded image when cancel semaphore is set" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 0)
      expect(sshable).to receive(:_cmd).with("sudo rm -f /var/storage/images/my-image-20230303.raw")
      dbi.incr_cancel
      expect { dbi.update_available_storage_space }.to exit({"msg" => "operation cancelled"})
      expect(bi).not_to exist
    end

    it "fails if image size is zero" do
      BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 0)
      expect(sshable).to receive(:_cmd).with("stat -c %s /var/storage/images/my-image-20230303.raw").and_return("0")
      expect { dbi.update_available_storage_space }.to raise_error RuntimeError, "Downloaded boot image has zero size"
    end

    it "updates available storage space" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 0)
      sd = StorageDevice.create(
        vm_host_id: vm_host.id,
        name: "DEFAULT",
        total_storage_gib: 50,
        available_storage_gib: 35,
        enabled: true,
      )
      expect(sshable).to receive(:_cmd).with("stat -c %s /var/storage/images/my-image-20230303.raw").and_return("2361393152")
      expect { dbi.update_available_storage_space }.to hop("activate_boot_image")
      expect(sd.reload.available_storage_gib).to eq(32)
      expect(bi.reload.size_gib).to eq(3)
    end

    it "checks the correct path when version resolves to default" do
      version = described_class::BOOT_IMAGE_SHA256.dig("ubuntu-noble", vm_host.arch).keys.max
      BootImage.create(vm_host_id: vm_host.id, name: "ubuntu-noble", version:, size_gib: 0)
      refresh_frame(dbi, new_values: {"image_name" => "ubuntu-noble", "version" => nil})
      sd = StorageDevice.create(
        vm_host_id: vm_host.id,
        name: "DEFAULT",
        total_storage_gib: 50,
        available_storage_gib: 35,
        enabled: true,
      )
      expect(sshable).to receive(:_cmd).with("stat -c %s /var/storage/images/ubuntu-noble-#{version}.raw").and_return("2361393152")
      expect { dbi.update_available_storage_space }.to hop("activate_boot_image")
      expect(sd.reload.available_storage_gib).to eq(32)
    end
  end

  describe "#activate_boot_image" do
    it "activates the boot image and logs completion" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 3)
      expect(bi.activated_at).to be_nil
      expect(Clog).to receive(:emit).with("Boot image download completed", anything).and_call_original
      expect { dbi.activate_boot_image }.to exit({"msg" => "image downloaded", "name" => "my-image", "version" => "20230303"})
      expect(bi.reload.activated_at).to be <= Time.now
    end

    it "removes the boot image without logging when cancel semaphore is set" do
      bi = BootImage.create(vm_host_id: vm_host.id, name: "my-image", version: "20230303", size_gib: 3)
      dbi.incr_cancel
      expect(Clog).not_to receive(:emit)
      expect { dbi.activate_boot_image }.to exit({"msg" => "operation cancelled"})
      expect(bi.reload.activated_at).to be_nil
      expect(Strand.where(prog: "RemoveBootImage", stack: Sequel.pg_jsonb_wrap([{"subject_id" => bi.id}])).count).to eq(1)
    end
  end

  describe "render_arch" do
    it "errors on an unexpected architecture" do
      expect { described_class.render_arch("nope", arm64: "a", x64: "x") }.to raise_error RuntimeError, "BUG: inexhaustive render code (arch: nope)"
    end
  end
end

# frozen_string_literal: true

require_relative "../lib/vhost_block_backend"

RSpec.describe VhostBlockBackend do
  let(:v031) { described_class.new("v0.3.1") }
  let(:v042) { described_class.new("v0.4.2") }
  let(:v050) { described_class.new("v0.5.0") }
  let(:v070) { described_class.new("v0.7.0") }

  describe "#config_v2?" do
    it "returns true for v0.4.0 and later" do
      expect(v042.config_v2?).to be true
    end

    it "returns false for versions before v0.4.0" do
      expect(v031.config_v2?).to be false
    end
  end

  describe "#supports_archive?" do
    it "returns true for v0.4.0 and later" do
      expect(v042.supports_archive?).to be true
    end

    it "returns false for versions before v0.4.0" do
      expect(v031.supports_archive?).to be false
    end
  end

  describe "#supports_remote_stripe_server?" do
    it "returns true for v0.5.0 and later" do
      expect(v050.supports_remote_stripe_server?).to be true
    end

    it "returns false for versions before v0.5.0" do
      expect(v042.supports_remote_stripe_server?).to be false
    end
  end

  describe "#supports_disposable_volume_optimizations?" do
    it "returns true for v0.7.0 and later" do
      expect(described_class.new("v0.7.0").supports_disposable_volume_optimizations?).to be true
    end

    it "returns false for versions before v0.7.0" do
      expect(described_class.new("v0.6.0").supports_disposable_volume_optimizations?).to be false
    end
  end

  describe "#supports_stats_rpc?" do
    it "returns true for v0.4.0 and later" do
      expect(v042.supports_stats_rpc?).to be true
    end

    it "returns false for versions before v0.4.0" do
      expect(v031.supports_stats_rpc?).to be false
    end
  end

  describe "#remote_stripe_server_path" do
    it "points at the remote-stripe-server binary in the version dir" do
      expect(v050.remote_stripe_server_path).to eq("/opt/vhost-block-backend/v0.5.0/remote-stripe-server")
    end
  end

  describe "#sha256" do
    it "returns the sha256 for a known version and arch" do
      allow(Arch).to receive(:sym).and_return(:x64)
      expect(v070.sha256).to eq("45026c7a64ff6891ad41f28111b6185bb8234515de327f99a11312e62c328c6d")
    end

    it "returns the sha256 for arm64" do
      allow(Arch).to receive(:sym).and_return(:arm64)
      expect(v070.sha256).to eq("c87425c4e7cb9003eebb3a49a6f44927ff51c02da28fcbb27e0f6de3f18292b0")
    end

    it "fails for an unsupported version" do
      allow(Arch).to receive(:sym).and_return(:x64)
      backend = described_class.new("v9.9.9")
      expect { backend.sha256 }.to raise_error(/Unsupported version/)
    end

    it "fails for versions older than v0.7.0" do
      allow(Arch).to receive(:sym).and_return(:x64)
      expect { v042.sha256 }.to raise_error("Unsupported version: v0.4.2, x64")
    end
  end

  describe "#url" do
    it "returns the ubiblk tar.gz URL" do
      allow(Arch).to receive(:sym).and_return(:x64)
      expect(v042.url).to eq("https://github.com/ubicloud/ubiblk/releases/download/v0.4.2/ubiblk-x64.tar.gz")
    end

    it "uses the correct arch in the URL" do
      allow(Arch).to receive(:sym).and_return(:arm64)
      expect(v042.url).to eq("https://github.com/ubicloud/ubiblk/releases/download/v0.4.2/ubiblk-arm64.tar.gz")
    end
  end

  describe "#dir" do
    it "returns the versioned install directory" do
      expect(v042.dir).to eq("/opt/vhost-block-backend/v0.4.2")
    end
  end

  describe "#bin_path" do
    it "returns path to vhost-backend binary" do
      expect(v042.bin_path).to eq("/opt/vhost-block-backend/v0.4.2/vhost-backend")
    end
  end

  describe "#init_metadata_path" do
    it "returns path to init-metadata binary" do
      expect(v042.init_metadata_path).to eq("/opt/vhost-block-backend/v0.4.2/init-metadata")
    end
  end

  describe "#archive_path" do
    it "returns path to archive binary" do
      expect(v042.archive_path).to eq("/opt/vhost-block-backend/v0.4.2/archive")
    end
  end

  describe "#dump_metadata_path" do
    it "returns path to dump-metadata binary" do
      expect(v042.dump_metadata_path).to eq("/opt/vhost-block-backend/v0.4.2/dump-metadata")
    end
  end

  describe "#download" do
    let(:dir) { "/opt/vhost-block-backend/v0.7.0" }
    let(:temp_tarball) { "/tmp/vhost-backend-v0.7.0.tar.gz" }

    before do
      allow(Arch).to receive(:sym).and_return(:x64)
      expect(v070).to receive(:puts)
        .with("Downloading ubiblk package from https://github.com/ubicloud/ubiblk/releases/download/v0.7.0/ubiblk-x64.tar.gz")
    end

    it "downloads, extracts, and removes the tarball" do
      expect(v070).to receive(:curl_file)
        .with("https://github.com/ubicloud/ubiblk/releases/download/v0.7.0/ubiblk-x64.tar.gz", temp_tarball)
        .and_return("45026c7a64ff6891ad41f28111b6185bb8234515de327f99a11312e62c328c6d")
      expect(FileUtils).to receive(:mkdir_p).with(dir)
      expect(FileUtils).to receive(:cd).with(dir).and_yield
      expect(v070).to receive(:_run_command).with("tar", "-xzf", temp_tarball)
      expect(FileUtils).to receive(:rm_f).with(temp_tarball)

      v070.download
    end

    it "raises an error if the SHA-256 digest is incorrect" do
      expect(v070).to receive(:curl_file).and_return("wrongsha256")
      # mkdir_p, cd, r are NOT called when sha256 fails immediately after download
      expect(FileUtils).not_to receive(:mkdir_p)
      expect { v070.download }.to raise_error("Invalid SHA-256 digest")
    end
  end
end

# frozen_string_literal: true

require "tempfile"
require_relative "../lib/walg_env"

RSpec.describe WalgEnv do
  describe ".args" do
    def args_for(config)
      Tempfile.create("wal-g.env") do |f|
        f.write(config)
        f.flush
        described_class.args(f.path)
      end
    end

    it "forces HTTP/1.1 when wal-g stores to GCS" do
      expect(args_for("WALG_GS_PREFIX=gs://pt123\nPGHOST=/var/run/postgresql\n")).to eq(["env", "GODEBUG=http2client=0"])
    end

    it "adds nothing for S3-compatible storage" do
      expect(args_for("WALG_S3_PREFIX=s3://pt123\nAWS_REGION=us-east-1\n")).to eq([])
    end

    it "reads the wal-g config by default" do
      expect(File).to receive(:foreach).with("/etc/postgresql/wal-g.env").and_return(["WALG_S3_PREFIX=s3://pt123\n"].each)
      expect(described_class.args).to eq([])
    end
  end
end

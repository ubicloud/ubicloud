# frozen_string_literal: true

require "fileutils"
require_relative "../../common/lib/arch"
require_relative "../../common/lib/util"

class VhostBlockBackend
  SHA256_BY_VERSION_AND_ARCH = {
    ["v0.7.0", :x64] => "45026c7a64ff6891ad41f28111b6185bb8234515de327f99a11312e62c328c6d",
    ["v0.7.0", :arm64] => "c87425c4e7cb9003eebb3a49a6f44927ff51c02da28fcbb27e0f6de3f18292b0",
  }.freeze

  SHA256_BY_VERSION_AND_ARCH.each_key(&:freeze)

  def initialize(version)
    @version = version
    parsed = Gem::Version.new(version.delete_prefix("v"))
    @v0_4_or_later = parsed >= Gem::Version.new("0.4.0")
    @v0_5_or_later = parsed >= Gem::Version.new("0.5.0")
    @v0_7_or_later = parsed >= Gem::Version.new("0.7.0")
  end

  def config_v2?
    @v0_4_or_later
  end

  def supports_archive?
    @v0_4_or_later
  end

  # The remote stripe server (serve a volume over the remote stripe protocol)
  # ships from v0.5.0 onwards.
  def supports_remote_stripe_server?
    @v0_5_or_later
  end

  # Under the danger_zone flag, v0.7.0 keeps the stripe map in RAM and
  # serves reads of unfetched stripes from the image. v0.6.0 accepted the
  # flag under another name.
  def supports_disposable_volume_optimizations?
    @v0_7_or_later
  end

  def supports_stats_rpc?
    @v0_4_or_later
  end

  def sha256
    SHA256_BY_VERSION_AND_ARCH.fetch([@version, Arch.sym]) do
      fail "Unsupported version: #{@version}, #{Arch.sym}"
    end
  end

  def url
    "https://github.com/ubicloud/ubiblk/releases/download/#{@version}/ubiblk-#{Arch.sym}.tar.gz"
  end

  def dir
    "/opt/vhost-block-backend/#{@version}"
  end

  def bin_path
    "#{dir}/vhost-backend"
  end

  def init_metadata_path
    "#{dir}/init-metadata"
  end

  def archive_path
    "#{dir}/archive"
  end

  def dump_metadata_path
    "#{dir}/dump-metadata"
  end

  def remote_stripe_server_path
    "#{dir}/remote-stripe-server"
  end

  def download
    temp_tarball = "/tmp/vhost-backend-#{@version}.tar.gz"
    puts "Downloading ubiblk package from #{url}"
    downloaded_sha256 = curl_file(url, temp_tarball)
    fail "Invalid SHA-256 digest" unless downloaded_sha256 == sha256
    FileUtils.mkdir_p(dir)
    FileUtils.cd dir do
      r "tar", "-xzf", temp_tarball
    end
    FileUtils.rm_f temp_tarball
  end
end

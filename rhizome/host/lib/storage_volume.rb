# frozen_string_literal: true

require_relative "../../common/lib/util"

require "fileutils"
require "json"
require "openssl"
require "base64"
require "yaml"
require_relative "boot_image"
require_relative "device_resolver"
require_relative "vm_path"
require_relative "storage_key_encryption"
require_relative "kek_pipe"
require_relative "storage_path"
require "perfect_toml"
require_relative "vhost_block_backend"

class StorageVolume
  include KekPipe
  include DeviceResolver

  attr_reader :image_path, :read_only
  def initialize(vm_name, params)
    fail "unencrypted non-read-only volumes are not supported" if !params["encrypted"] && !params["read_only"]
    @vm_name = vm_name
    @vhost_backend_version = params["vhost_block_backend_version"]
    @disk_index = params["disk_index"]
    @device_id = params["device_id"]
    @disk_size_gib = params["size_gib"]
    @image_path = BootImage.new(params["image"], params["image_version"]).image_path if params["image"]
    @device = params["storage_device"] || DEFAULT_STORAGE_DEVICE
    @read_only = params["read_only"] || false
    @max_read_mbytes_per_sec = params["max_read_mbytes_per_sec"]
    @max_write_mbytes_per_sec = params["max_write_mbytes_per_sec"]
    @slice = params.fetch("slice_name", "system.slice")
    @num_queues = params.fetch("num_queues", 1)
    @queue_size = params.fetch("queue_size", 256)
    @seg_count_max = Integer(params.fetch("seg_count_max", 4))
    @seg_size_max = Integer(params.fetch("seg_size_max", 64 * 1024))
    @poll_timeout_us = Integer(params.fetch("poll_timeout_us", 1000))
    @copy_on_read = params.fetch("copy_on_read", false)
    @track_written = params.fetch("track_written", false)
    @stripe_sector_count_shift = Integer(params.fetch("stripe_sector_count_shift", 11))
    @allow_disposable_volume_optimizations = params.fetch("allow_disposable_volume_optimizations", false)
    @preallocate = params.fetch("preallocate", false)
    @allowed_cpus = params["allowed_cpus"]
    @archive_source = params["archive_source"]
    @remote_source = params["remote_source"]
    @boost_io_until_caught_up = params.fetch("boost_io_until_caught_up", false)
  end

  def vp
    @vp ||= VmPath.new(@vm_name)
  end

  def vhost_backend
    @vhost_backend ||= VhostBlockBackend.new(@vhost_backend_version)
  end

  def use_config_v2?
    @vhost_backend_version && vhost_backend.config_v2?
  end

  def prep(key_wrapping_secrets)
    # VmSetup should prevent this from being called on read-only volumes, but
    # check again to fail loudly if it is violated.
    fail "Cannot prep read-only volumes" if @read_only

    # Device path is intended to be created by system admin, so fail loudly if
    # it doesn't exist
    fail "Storage device directory doesn't exist: #{sp.device_path}" if !File.exist?(sp.device_path)

    FileUtils.mkdir_p storage_dir
    FileUtils.chown @vm_name, @vm_name, storage_dir
    encryption_key = generate_data_encryption_key

    create_empty_disk_file(disk_size_mib: vhost_backend_disk_size_mib, preallocate: @preallocate)
    prep_vhost_backend(encryption_key, key_wrapping_secrets)
  end

  def has_source?
    !!(@image_path || @archive_source || @remote_source)
  end

  def requires_metadata?
    has_source? || @track_written
  end

  def prep_vhost_backend(encryption_key, key_wrapping_secrets)
    vhost_backend_create_config(encryption_key, key_wrapping_secrets)
    vhost_backend_create_metadata(key_wrapping_secrets) if requires_metadata?
    vhost_backend_create_service_file
  end

  def vhost_backend_create_config(encryption_key, key_wrapping_secrets)
    if @allow_disposable_volume_optimizations && !vhost_backend.supports_disposable_volume_optimizations?
      fail "vhost block backend version #{@vhost_backend_version} does not support disposable volume optimizations"
    end

    if use_config_v2?
      write_config_file(sp.vhost_backend_stripe_source_config, v2_stripe_source_toml) if has_source?
      write_config_file(sp.vhost_backend_secrets_config, v2_secrets_toml(encryption_key, key_wrapping_secrets))
      write_config_file(sp.vhost_backend_config, v2_main_toml)
    else
      config = vhost_backend_config(encryption_key, key_wrapping_secrets)
      write_config_file(sp.vhost_backend_config, config.to_yaml)
    end
  end

  def write_config_file(path, content)
    safe_write_to_file(path, perm: 0o600, owner: @vm_name) do |file|
      file.write(content)
      fsync_or_fail(file)
    end

    sync_parent_dir(path)
  end

  def vhost_backend_create_metadata(key_wrapping_secrets)
    metadata_path = sp.vhost_backend_metadata

    safe_write_to_file(metadata_path, perm: 0o600, owner: @vm_name) do |file|
      file.truncate(8 * 1024 * 1024)
    end

    vhost_backend_create_encrypted_metadata(key_wrapping_secrets)

    sync_parent_dir(metadata_path)
  end

  def vhost_backend_create_encrypted_metadata(key_wrapping_secrets)
    cmd = [
      "sudo", "-u", @vm_name,
      vhost_backend.init_metadata_path,
      "-s", @stripe_sector_count_shift.to_s,
      "--config", sp.vhost_backend_config,
    ]
    cmd.push("--kek", sp.kek_pipe) unless use_config_v2?

    run_with_kek_pipe(cmd,
      kek_pipe: sp.kek_pipe,
      kek_content: vhost_backend_kek(key_wrapping_secrets),
      owner: @vm_name)
  end

  def vhost_backend_create_service_file
    # v2 config embeds the kek pipe path in the TOML, so no --kek CLI arg needed
    kek_arg = if !use_config_v2?
      "--kek #{sp.kek_pipe}"
    end

    if needs_network?
      # An archive (S3) or remote stripe source needs outbound network access.
      restrict_address_families = "AF_UNIX AF_INET AF_INET6"
      private_network = "no"
    else
      restrict_address_families = "AF_UNIX"
      private_network = "yes"
      ip_address_deny = "any"
    end

    # systemd-analyze security result:
    # Overall exposure level for #{vhost_user_block_service}: 0.5 SAFE
    allowed_cpus_line = @allowed_cpus ? "AllowedCPUs=#{@allowed_cpus.join(" ")}\n" : ""

    service_file_path = "/etc/systemd/system/#{vhost_user_block_service}"
    File.write(service_file_path, <<~SERVICE)
        [Unit]
        Description=#{service_description}
        After=network.target

        [Service]
        Slice=#{@slice}
        #{allowed_cpus_line}Environment=RUST_LOG=info
        Environment=RUST_BACKTRACE=1
        ExecStart=#{vhost_backend.bin_path} --config #{sp.vhost_backend_config} #{kek_arg}
        Restart=no
        User=#{@vm_name}
        Group=#{@vm_name}
        #{systemd_io_rate_limits}

        RemoveIPC=true
        NoNewPrivileges=true
        CapabilityBoundingSet=
        AmbientCapabilities=
        
        PrivateDevices=true
        DevicePolicy=closed
        DeviceAllow=/dev/null rw
        DeviceAllow=/dev/zero rw
        DeviceAllow=/dev/urandom rw
        DeviceAllow=/dev/random rw

        ProtectSystem=full
        ProtectHome=tmpfs
        ReadWritePaths=#{storage_root}
        PrivateTmp=true
        PrivateMounts=true

        ProtectKernelModules=true
        ProtectKernelTunables=true
        ProtectControlGroups=true
        ProtectClock=true
        ProtectHostname=true
        LockPersonality=true
        ProtectKernelLogs=true
        ProtectProc=invisible
        
        RestrictAddressFamilies=#{restrict_address_families}
        RestrictNamespaces=true
        SystemCallArchitectures=native
        SystemCallFilter=@system-service

        MemoryDenyWriteExecute=yes
        RestrictSUIDSGID=yes
        RestrictRealtime=yes
        ProcSubset=pid
        PrivateNetwork=#{private_network}
        PrivateUsers=yes
        IPAddressDeny=#{ip_address_deny}

        [Install]
        WantedBy=multi-user.target
    SERVICE
  end

  def needs_network?
    !!(@archive_source || @remote_source)
  end

  def service_description
    "Vhost Block Backend Service for #{@vm_name}"
  end

  def io_rate_limit_properties
    limits = {IOReadBandwidthMax: @max_read_mbytes_per_sec,
              IOWriteBandwidthMax: @max_write_mbytes_per_sec}.compact
    return [] if limits.empty?

    dev = persistent_device_id(storage_dir)
    limits.map { |(key, mb)| "#{key}=#{dev} #{mb * 1024 * 1024}" }
  end

  def systemd_io_rate_limits
    # Uncapped during warm-up; apply_io_limits reapplies the cap afterward.
    return "" if @boost_io_until_caught_up

    io_rate_limit_properties.join("\n")
  end

  def apply_io_limits
    return unless vhost_user_block_service

    props = io_rate_limit_properties
    return if props.empty?

    r "systemctl", "set-property", vhost_user_block_service, *props
  end

  def vhost_backend_config(encryption_key, key_wrapping_secrets)
    config = {
      "path" => disk_file,
      "socket" => vhost_sock,
      "num_queues" => @num_queues,
      "queue_size" => @queue_size,
      "seg_size_max" => @seg_size_max,
      "seg_count_max" => @seg_count_max,
      "copy_on_read" => @copy_on_read,
      "poll_queue_timeout_us" => @poll_timeout_us,
      "device_id" => @device_id,
      "write_through" => write_through_device?,
      "rpc_socket_path" => sp.rpc_socket_path,
    }

    if @image_path
      config["image_path"] = @image_path
      config["metadata_path"] = sp.vhost_backend_metadata
    end

    key_encryption = StorageKeyEncryption.new(key_wrapping_secrets)
    key1_wrapped_b64 = key_encryption.wrap_key_b64(encryption_key[:key])
    key2_wrapped_b64 = key_encryption.wrap_key_b64(encryption_key[:key2])
    config["encryption_key"] = [key1_wrapped_b64, key2_wrapped_b64]

    config
  end

  def v2_main_toml
    tables = {
      "include" => v2_includes,
      "device" => v2_device_table,
      "tuning" => v2_tuning_table,
      "encryption" => v2_encryption_table,
    }
    tables["danger_zone"] = v2_danger_zone_table if @allow_disposable_volume_optimizations
    PerfectTOML.generate(tables)
  end

  def v2_danger_zone_table
    {"enabled" => true, "allow_disposable_volume_optimizations" => true}
  end

  def v2_includes
    includes = []
    includes << File.basename(sp.vhost_backend_stripe_source_config) if has_source?
    includes << File.basename(sp.vhost_backend_secrets_config)
    includes
  end

  def v2_device_table
    hash = {
      "data_path" => disk_file,
      "vhost_socket" => vhost_sock,
      "rpc_socket" => sp.rpc_socket_path,
      "device_id" => @device_id,
      "track_written" => @track_written,
    }
    hash["metadata_path"] = sp.vhost_backend_metadata if requires_metadata?
    hash
  end

  def v2_tuning_table
    {
      "num_queues" => @num_queues,
      "queue_size" => @queue_size,
      "seg_size_max" => @seg_size_max,
      "seg_count_max" => @seg_count_max,
      "poll_timeout_us" => @poll_timeout_us,
      "write_through" => write_through_device?,
    }
  end

  def v2_encryption_table
    {"xts_key" => {"ref" => "xts-key"}}
  end

  def v2_secrets_toml(encryption_key, key_wrapping_secrets)
    kek_bytes = Base64.decode64(key_wrapping_secrets["key"])
    xts_plaintext = [encryption_key[:key]].pack("H*") + [encryption_key[:key2]].pack("H*")
    xts_key_name = "xts-key" # we use the key name as auth_data in aes256-gcm
    wrapped_xts_b64 = Base64.strict_encode64(
      StorageKeyEncryption.aes256gcm_encrypt(kek_bytes, xts_key_name, xts_plaintext),
    )

    secrets = {
      xts_key_name => wrapped_kek_secret(wrapped_xts_b64),
      "kek" => {"source" => {"file" => sp.kek_pipe}, "encoding" => "base64"},
    }

    if @archive_source
      secrets["archive-access-key"] = wrapped_kek_secret(@archive_source["encrypted_access_key_id"])
      secrets["archive-secret-key"] = wrapped_kek_secret(@archive_source["encrypted_secret_access_key"])
      secrets["archive-kek"] = wrapped_kek_secret(@archive_source["encrypted_archive_kek"])
    end

    if @remote_source
      secrets["remote-psk"] = wrapped_kek_secret(@remote_source["encrypted_psk"])
    end

    PerfectTOML.generate({"secrets" => secrets})
  end

  def wrapped_kek_secret(inline)
    {"source" => {"inline" => inline}, "encoding" => "base64", "encrypted_by" => {"ref" => "kek"}}
  end

  def v2_stripe_source_toml
    hash = if @archive_source
      {
        "type" => "archive",
        "storage" => "s3",
        "bucket" => @archive_source["bucket"],
        "prefix" => @archive_source["prefix"],
        "region" => @archive_source["region"],
        "endpoint" => @archive_source["endpoint"],
        "autofetch" => @archive_source.fetch("autofetch", false),
        "access_key_id" => {"ref" => "archive-access-key"},
        "secret_access_key" => {"ref" => "archive-secret-key"},
        "archive_kek" => {"ref" => "archive-kek"},
      }
    elsif @remote_source
      {
        "type" => "remote",
        "address" => @remote_source["address"],
        "autofetch" => @remote_source.fetch("autofetch", false),
        "psk" => {"identity" => @remote_source["psk_identity"], "secret" => {"ref" => "remote-psk"}},
      }
    else
      {
        "type" => "raw",
        "image_path" => @image_path,
        "copy_on_read" => @copy_on_read,
      }
    end
    PerfectTOML.generate({"stripe_source" => hash})
  end

  def vhost_backend_kek(key_wrapping_secrets)
    if use_config_v2?
      # In v2, aes256-gcm nonce (init_vector) is stored as part of the wrapped
      # key, and auth_data is key name, so just pass the base64-encoded
      # aes256-gcm key.
      key_wrapping_secrets["key"]
    else
      {
        "method" => "aes256-gcm",
        "key" => key_wrapping_secrets["key"].strip,
        "init_vector" => key_wrapping_secrets["init_vector"].strip,
        "auth_data" => Base64.strict_encode64(key_wrapping_secrets["auth_data"]).strip,
      }.to_yaml
    end
  end

  def write_through_device?
    st = File.stat(disk_file)

    rp = File.realpath("/sys/dev/block/#{st.dev_major}:#{st.dev_minor}")
    dev = File.basename(rp)
    base = File.exist?("/sys/block/#{dev}") ? dev : File.basename(File.dirname(rp))

    File.read("/sys/block/#{base}/queue/write_cache").include?("write through")
  end

  def start(key_wrapping_secrets)
    # VmSetup should prevent this from being called on read-only volumes, but
    # check again to fail loudly if it is violated.
    fail "Cannot start read-only volumes" if @read_only

    vhost_backend_start(key_wrapping_secrets)
  end

  def vhost_backend_start(key_wrapping_secrets)
    # Stop the service in case this is a retry.
    r "systemctl", "stop", vhost_user_block_service

    rm_if_exists(vhost_sock)
    rm_if_exists(sp.rpc_socket_path)

    with_kek_pipe(sp.kek_pipe, owner: @vm_name) do |kek_pipe|
      r "systemctl", "start", vhost_user_block_service
      write_kek_to_pipe(kek_pipe, vhost_backend_kek(key_wrapping_secrets))
    end
  end

  def dump_metadata(key_wrapping_secrets)
    fail "vhost block backend version #{@vhost_backend_version} does not support dump-metadata" unless @vhost_backend_version && vhost_backend.config_v2?

    run_with_kek_pipe(
      [
        "sudo", "-u", @vm_name,
        vhost_backend.dump_metadata_path,
        "--config", sp.vhost_backend_config,
      ],
      kek_pipe: sp.kek_pipe,
      kek_content: vhost_backend_kek(key_wrapping_secrets),
      owner: @vm_name,
    )
  end

  def stop_service_if_loaded(name)
    r "systemctl", "stop", name
  rescue CommandFail => e
    raise unless e.stderr.include?("not loaded")
  end

  def purge_vhost_backend
    stop_service_if_loaded(sp.vhost_backend_service)
    rm_if_exists("/etc/systemd/system/#{sp.vhost_backend_service}")
    rm_if_exists("/etc/systemd/system.control/#{sp.vhost_backend_service}.d")
    rm_if_exists(vhost_sock)
  end

  def generate_data_encryption_key
    data_encryption_key = OpenSSL::Cipher.new("aes-256-xts").random_key.unpack1("H*")

    {
      cipher: "AES_XTS",
      key: data_encryption_key[..63],
      key2: data_encryption_key[64..],
    }
  end

  # Size (MiB) of a vhost-backend disk.raw: the requested size_gib, or the source
  # volume's actual disk.raw size when moving (remote_source["disk_size_bytes"]),
  # whichever is larger.
  def vhost_backend_disk_size_mib
    nominal_mib = @disk_size_gib * 1024
    source_bytes = @remote_source && @remote_source["disk_size_bytes"]
    return nominal_mib unless source_bytes

    mib = 1024 * 1024
    source_mib = (source_bytes + mib - 1) / mib # round up to whole MiB
    [nominal_mib, source_mib].max
  end

  def create_empty_disk_file(disk_size_mib: @disk_size_gib * 1024, preallocate: false)
    FileUtils.touch(disk_file)
    File.truncate(disk_file, disk_size_mib * 1024 * 1024)
    r "fallocate", "-l", (disk_size_mib * 1024 * 1024).to_s, disk_file if preallocate

    set_disk_file_permissions
  end

  def set_disk_file_permissions
    FileUtils.chown @vm_name, @vm_name, disk_file

    # don't allow others to read user's disk
    FileUtils.chmod "u=rw,g=r,o=", disk_file
  end

  def vhost_user_block_service
    @vhost_user_block_service ||= sp.vhost_backend_service if @vhost_backend_version
  end

  def sp
    @sp ||= StoragePath.new(@vm_name, @device, @disk_index)
  end

  def storage_root
    @storage_root ||= sp.storage_root
  end

  def storage_dir
    @storage_dir ||= sp.storage_dir
  end

  def disk_file
    @disk_file ||= sp.disk_file
  end

  def vhost_sock
    @vhost_sock ||= sp.vhost_sock
  end

  attr_reader :num_queues

  attr_reader :queue_size
end

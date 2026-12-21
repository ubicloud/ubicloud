# frozen_string_literal: true

require "yaml"

module Option
  ai_models = YAML.load_file("config/ai_models.yml")
  AI_MODELS = ai_models.select { it["enabled"] }.freeze

  def self.locations(only_visible: true, visible_location_names: [].freeze)
    Location.where(project_id: nil).order(:display_name).all.select { |pl| !only_visible || pl.visible || visible_location_names.include?(pl.name) }
  end

  def self.kubernetes_locations
    Location.where(name: ["hetzner-fsn1", "leaseweb-wdc02"]).all
  end

  def self.kubernetes_versions
    ["v1.37", "v1.36", "v1.35", "v1.34", "v1.33"].freeze
  end

  def self.selectable_kubernetes_versions
    kubernetes_versions.first(2)
  end

  MACHINE_IMAGE_SEARCH_LOCATIONS = {
    Location::HETZNER_FSN1_ID => [Location::HETZNER_FSN1_ID, Location::HETZNER_HEL1_ID],
    Location::HETZNER_HEL1_ID => [Location::HETZNER_HEL1_ID, Location::HETZNER_FSN1_ID],
  }.each_value(&:freeze).freeze

  def self.machine_image_search_locations(location_id)
    MACHINE_IMAGE_SEARCH_LOCATIONS.fetch(location_id, [location_id])
  end

  def self.kubernetes_minor_version(version)
    version[/^v\d+\.(\d+)$/, 1].to_i
  end

  def self.kubernetes_upgrade_candidate(version)
    {
      "v1.33" => "v1.34",
      "v1.34" => "v1.35",
      "v1.35" => "v1.36",
      "v1.36" => "v1.37",
    }.freeze[version]
  end

  def self.families
    Option::VmFamilies.select { it.visible }
  end

  def self.aws_instance_type_name(family, vcpu_count)
    suffix = if vcpu_count == 1
      "medium"
    elsif vcpu_count == 2
      "large"
    elsif vcpu_count == 4
      "xlarge"
    else
      "#{vcpu_count / 4}xlarge"
    end

    "#{family}.#{suffix}"
  end

  # Neither half of the machine type name is derivable from our family name,
  # so both come from the family config.
  def self.gcp_instance_type_name(family, vcpu_count, lssd: true)
    config = GCP_FAMILY_VM_CONFIG.fetch(family)
    "#{config[:gce_prefix]}-#{vcpu_count}#{"-#{config[:gce_suffix]}" if lssd && config[:gce_suffix]}"
  end

  # Local SSDs the VM nexus attaches itself: none when the machine type
  # bundles them, otherwise one per ssd_gib of data volume.
  def self.gcp_local_ssd_count(family, data_gib)
    config = GCP_FAMILY_VM_CONFIG.fetch(family)
    config[:gce_suffix] ? 0 : data_gib / config[:ssd_gib]
  end

  # Whole GiB, since vm.memory_gib is an integer column: c4 ratios are
  # fractional (3.75 and 7.75), and a few shapes do not follow their family's
  # ratio at all and are listed in memory_gib_overrides.
  def self.gcp_memory_gib(family, vcpu_count)
    config = GCP_FAMILY_VM_CONFIG.fetch(family)
    config.dig(:memory_gib_overrides, vcpu_count) || (vcpu_count * config[:mem_ratio]).floor
  end

  def self.vring_workers(vcpus)
    [1, vcpus / 2].max
  end

  generic_local_storage_vcpus = [2, 4, 8, 16, 32, 48, 64]
  rgd_families_local_storage_vcpus = [1, *generic_local_storage_vcpus]
  ebs_families_vcpus = [2, 4, 8, 16, 32, 64]
  i_families_local_storage_vcpus = [2, 4, 8, 16, 32, 48, 64, 96, 192]
  ie_families_local_storage_vcpus = [2, 4, 8, 12, 24, 48, 72, 96, 192]

  AWS_FAMILY_VM_CONFIG = {
    # Compute optimized: vcpu * 2 memory
    "c6gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 2, arch: "arm64"},
    "c7gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 2, arch: "arm64"},
    "c8gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 2, arch: "arm64"},
    "c6id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 2, arch: "x64"},
    "c8id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 2, arch: "x64"},
    # General purpose: vcpu * 4 memory
    "m6a" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "x64"},
    "m7a" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "x64"},
    "m7i" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "x64"},
    "m8a" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "x64"},
    "m8i" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "x64"},
    "m7g" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "arm64"},
    "m8g" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "arm64"},
    "m9g" => {vcpus: ebs_families_vcpus, mem_ratio: 4, arch: "arm64"},
    "m6gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 4, arch: "arm64"},
    "m7gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 4, arch: "arm64"},
    "m8gd" => {vcpus: generic_local_storage_vcpus, mem_ratio: 4, arch: "arm64"},
    "m6id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 4, arch: "x64"},
    "m8id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 4, arch: "x64"},
    # Storage optimized: vcpu * 8 memory
    "i8g" => {vcpus: i_families_local_storage_vcpus, mem_ratio: 8, arch: "arm64"},
    "i7i" => {vcpus: i_families_local_storage_vcpus, mem_ratio: 8, arch: "x64"},
    "i8ge" => {vcpus: ie_families_local_storage_vcpus, mem_ratio: 8, arch: "arm64"},
    "i7ie" => {vcpus: ie_families_local_storage_vcpus, mem_ratio: 8, arch: "x64"},
    # Memory optimized: vcpu * 8 memory
    "r6gd" => {vcpus: rgd_families_local_storage_vcpus, mem_ratio: 8, arch: "arm64"},
    "r7gd" => {vcpus: rgd_families_local_storage_vcpus, mem_ratio: 8, arch: "arm64"},
    "r8gd" => {vcpus: rgd_families_local_storage_vcpus, mem_ratio: 8, arch: "arm64"},
    "r6id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 8, arch: "x64"},
    "r8id" => {vcpus: generic_local_storage_vcpus, mem_ratio: 8, arch: "x64"},
  }.freeze

  AWS_FAMILY_OPTIONS = AWS_FAMILY_VM_CONFIG.keys.freeze

  c4a_shapes = {4 => 1, 8 => 2, 16 => 4, 32 => 6, 48 => 10, 64 => 14, 72 => 16}
  c4_shapes = {4 => 1, 8 => 1, 16 => 2, 24 => 4, 32 => 5, 48 => 8, 96 => 16, 144 => 24, 192 => 32, 288 => 48}
  c4d_shapes = {8 => 1, 16 => 1, 32 => 2, 48 => 4, 64 => 6, 96 => 8, 192 => 16, 384 => 32}
  c3d_shapes = {8 => 1, 16 => 1, 30 => 2, 60 => 4, 90 => 8, 180 => 16, 360 => 32}
  # n2d has no lssd machine type: the VM nexus attaches the local SSDs itself,
  # one or two per vcpu within the 24 GCE allows, and GCE would default the
  # boot disk to pd-standard.
  n2d_shapes = {2 => [2, 4], 4 => [4, 8], 8 => [8, 16], 16 => [16, 24], 32 => [24], 48 => [24], 64 => [24], 80 => [24], 96 => [24]}
  # n4d takes no local SSD and boots only from Hyperdisk. GitHub runners use
  # it, so it stays out of the Postgres options.
  n4d_shapes = {8 => 0, 16 => 0, 32 => 0}

  # shapes maps a vcpu count to the number of bundled local SSDs, or to the
  # counts a customer can pick, not to a storage size: the size is a count
  # times ssd_gib.
  GCP_FAMILY_VM_CONFIG = {
    "c4a-standard-lssd" => {gce_prefix: "c4a-standard", gce_suffix: "lssd", arch: "arm64", mem_ratio: 4, ssd_gib: 375, shapes: c4a_shapes},
    "c4a-highmem-lssd" => {gce_prefix: "c4a-highmem", gce_suffix: "lssd", arch: "arm64", mem_ratio: 8, ssd_gib: 375, shapes: c4a_shapes},
    "c4-standard-lssd" => {gce_prefix: "c4-standard", gce_suffix: "lssd", arch: "x64", mem_ratio: 3.75, ssd_gib: 375, shapes: c4_shapes},
    "c4-highmem-lssd" => {gce_prefix: "c4-highmem", gce_suffix: "lssd", arch: "x64", mem_ratio: 7.75, ssd_gib: 375, shapes: c4_shapes},
    "c4d-standard-lssd" => {gce_prefix: "c4d-standard", gce_suffix: "lssd", arch: "x64", mem_ratio: 3.875, ssd_gib: 375, shapes: c4d_shapes},
    "c4d-highmem-lssd" => {gce_prefix: "c4d-highmem", gce_suffix: "lssd", arch: "x64", mem_ratio: 7.875, ssd_gib: 375, shapes: c4d_shapes},
    # c3 has no highmem variant.
    "c3-standard-lssd" => {gce_prefix: "c3-standard", gce_suffix: "lssd", arch: "x64", mem_ratio: 4, ssd_gib: 375,
                           shapes: {4 => 1, 8 => 2, 22 => 4, 44 => 8, 88 => 16, 176 => 32}},
    "c3d-standard-lssd" => {gce_prefix: "c3d-standard", gce_suffix: "lssd", arch: "x64", mem_ratio: 4, ssd_gib: 375, shapes: c3d_shapes},
    "c3d-highmem-lssd" => {gce_prefix: "c3d-highmem", gce_suffix: "lssd", arch: "x64", mem_ratio: 8, ssd_gib: 375, shapes: c3d_shapes},
    # z3 is highmem only; the suffix selects local SSD per vcpu, not memory.
    "z3-highmem-standardlssd" => {gce_prefix: "z3-highmem", gce_suffix: "standardlssd", arch: "x64", mem_ratio: 8, ssd_gib: 3000,
                                  shapes: {14 => 1, 22 => 2, 44 => 3, 88 => 6, 176 => 12},
                                  # z3-highmem-176-standardlssd ships 1406 GiB, not the 1408 the 8x ratio gives.
                                  memory_gib_overrides: {176 => 1406}, live_migration_max_local_ssd_gib: 18000},
    "z3-highmem-highlssd" => {gce_prefix: "z3-highmem", gce_suffix: "highlssd", arch: "x64", mem_ratio: 8, ssd_gib: 3000,
                              shapes: {8 => 1, 16 => 2, 22 => 3, 32 => 4, 44 => 6, 88 => 12}, live_migration_max_local_ssd_gib: 18000},
    # z4d has no Persistent Disk, so it boots from Hyperdisk like n4d.
    "z4d-highmem-standardlssd" => {gce_prefix: "z4d-highmem", gce_suffix: "standardlssd", arch: "x64", mem_ratio: 7.875, ssd_gib: 3500,
                                   shapes: {16 => 1, 32 => 2, 48 => 3, 64 => 4, 96 => 6, 192 => 12, 384 => 24},
                                   boot_disk_type: "hyperdisk-balanced", live_migration_max_local_ssd_gib: 42000},
    "z4d-highmem-highlssd" => {gce_prefix: "z4d-highmem", gce_suffix: "highlssd", arch: "x64", mem_ratio: 7.875, ssd_gib: 3500,
                               shapes: {8 => 1, 16 => 2, 32 => 4, 48 => 6, 64 => 8, 96 => 12, 192 => 24},
                               boot_disk_type: "hyperdisk-balanced", live_migration_max_local_ssd_gib: 42000},
    "n2d-standard" => {gce_prefix: "n2d-standard", gce_suffix: nil, arch: "x64", mem_ratio: 4, ssd_gib: 375, shapes: n2d_shapes.merge(128 => [24], 224 => [24]), boot_disk_type: "pd-balanced"},
    "n2d-highmem" => {gce_prefix: "n2d-highmem", gce_suffix: nil, arch: "x64", mem_ratio: 8, ssd_gib: 375, shapes: n2d_shapes, boot_disk_type: "pd-balanced"},
    "n4d-standard" => {gce_prefix: "n4d-standard", gce_suffix: nil, arch: "x64", mem_ratio: 4, ssd_gib: 375, shapes: n4d_shapes, boot_disk_type: "hyperdisk-balanced", runner_only: true,
                       missing_zones: ["europe-west3-c"]},
  }.freeze

  # Only z3 and z4d cap the local SSD a VM can live migrate with. A VM over
  # its family's cap must terminate and restart on host maintenance.
  def self.gcp_on_host_maintenance(family, vcpu_count)
    limit = GCP_FAMILY_VM_CONFIG.fetch(family)[:live_migration_max_local_ssd_gib]
    (limit && GCP_STORAGE_SIZE_OPTIONS.fetch(family).fetch(vcpu_count).max > limit) ? "TERMINATE" : "MIGRATE"
  end

  GCP_FAMILY_OPTIONS = GCP_FAMILY_VM_CONFIG.reject { |_, config| config[:runner_only] }.keys.freeze

  # What AWS publishes per instance type: local disks as [count, size_gb]
  # and EBS limits. bin/generate_instance_availability.rb writes it.
  AWS_INSTANCE_TYPES = OptionTreeFilter.data.dig("providers", "aws", "instance_types").freeze

  # Families without local disks get a data volume of these sizes, which
  # match the local disks of same-sized families that have them.
  ebs_volume_size_options = {1 => [59], 2 => [118], 4 => [237], 8 => [474], 16 => [950], 32 => [1900], 48 => [2850], 64 => [3800], 96 => [5700], 128 => [7600], 192 => [11400]}.freeze
  AWS_STORAGE_SIZE_OPTIONS = AWS_FAMILY_VM_CONFIG.to_h { |family, config|
    disks = config[:vcpus].to_h { |vcpu| [vcpu, AWS_INSTANCE_TYPES.fetch(aws_instance_type_name(family, vcpu))["local_disks"]] }
    [family, disks.values.all? ? disks.transform_values { |count, size_gb| [count * size_gb] }.freeze : ebs_volume_size_options]
  }.freeze

  GCP_STORAGE_SIZE_OPTIONS = GCP_FAMILY_VM_CONFIG.transform_values { |config|
    config[:shapes].transform_values { |disk_counts| Array(disk_counts).map { it * config[:ssd_gib] } }.freeze
  }.freeze

  BootImage = Struct.new(:name, :display_name)
  BootImages = [
    ["gpu-ubuntu-resolute", "Ubuntu 26.04 for GPU VMs"],
    ["gpu-ubuntu-noble", "Ubuntu 24.04 for GPU VMs"],
    ["ubuntu-resolute", "Ubuntu Resolute 26.04 LTS"],
    ["ubuntu-noble", "Ubuntu Noble 24.04 LTS"],
    ["ubuntu-jammy", "Ubuntu Jammy 22.04 LTS"],
    ["debian-13", "Debian 13"],
    ["debian-12", "Debian 12"],
    ["almalinux-10", "AlmaLinux 10"],
    ["almalinux-9", "AlmaLinux 9"],
  ].map { |args| BootImage.new(*args) }.freeze

  VmFamily = Data.define(:name, :ui_descriptor, :visible, :require_shared_slice) do
    def display_name
      name.capitalize
    end
  end

  VmFamilies = [
    ["standard", "Dedicated CPU", true, false],
    ["premium", "Dedicated Premium CPU", false, false],
    ["burstable", "Shared CPU", true, true],
  ].map { |args| VmFamily.new(*args) }

  IoLimits = Data.define(:max_read_mbytes_per_sec, :max_write_mbytes_per_sec)
  NO_IO_LIMITS = IoLimits.new(nil, nil)

  VmSize = Struct.new(:name, :family, :vcpus, :cpu_percent_limit, :cpu_burst_percent_limit, :memory_gib, :storage_size_options, :io_limits, :vring_workers, :visible, :arch, :gpu_count, :gpu_device, :dedicated) do
    alias_method :display_name, :name
  end
  VmSizes = [2, 4, 8, 16, 30, 60].map {
    storage_size_options = [it * 20, it * 40]
    VmSize.new("standard-#{it}", "standard", it, it * 100, 0, it * 4, storage_size_options, NO_IO_LIMITS, vring_workers(it), true, "x64")
  }.push(
    VmSize.new("standard-120", "standard", 120, 12000, 0, 480, [800, 1600], NO_IO_LIMITS, vring_workers(120), false, "x64", nil, nil, true),
  ).concat([2, 4, 8, 16, 30, 60].map {
    storage_size_options = [it * 20, it * 40]
    VmSize.new("standard-#{it}", "standard", it, it * 100, 0, (it * 3.2).to_i, storage_size_options, NO_IO_LIMITS, vring_workers(it), false, "arm64")
  }).concat([2, 4, 8, 16, 30].map {
    storage_size_options = [it * 20, it * 40]
    VmSize.new("premium-#{it}", "premium", it, it * 100, 0, it * 4, storage_size_options, NO_IO_LIMITS, vring_workers(it), false, "x64")
  }).concat([1, 2, 4, 8].map { |gpu_count|
    vcpus = gpu_count * 28
    VmSize.new("b300-#{gpu_count}", "standard", vcpus, vcpus * 100, 0, gpu_count * 248, [1600, 3200], NO_IO_LIMITS, vring_workers(16), false, "x64", gpu_count, "3182", true)
  }).concat([1, 2].map {
    storage_size_options = [it * 10, it * 20]
    io_limits = IoLimits.new(it * 50, it * 50)
    VmSize.new("burstable-#{it}", "burstable", it, it * 50, it * 50, it * 2, storage_size_options, io_limits, 1, true, "x64")
  }).concat([1, 2].map {
    storage_size_options = [it * 10, it * 20]
    io_limits = IoLimits.new(it * 50, it * 50)
    VmSize.new("burstable-#{it}", "burstable", it, it * 50, it * 50, (it * 1.6).to_i, storage_size_options, io_limits, 1, false, "arm64")
  }).concat(AWS_FAMILY_VM_CONFIG.flat_map { |family, cfg|
    cfg[:vcpus].map { |vcpu|
      VmSize.new(aws_instance_type_name(family, vcpu), family, vcpu, vcpu * 100, 0,
        vcpu * cfg[:mem_ratio], AWS_STORAGE_SIZE_OPTIONS[family][vcpu], NO_IO_LIMITS, nil, false, cfg[:arch])
    }
  }).concat(GCP_FAMILY_VM_CONFIG.flat_map { |family, config|
    config[:shapes].keys.map { |vcpu|
      VmSize.new("#{family}-#{vcpu}", family, vcpu, vcpu * 100, 0,
        gcp_memory_gib(family, vcpu), GCP_STORAGE_SIZE_OPTIONS[family][vcpu], NO_IO_LIMITS, nil, false, config[:arch])
    }
  }).concat([1, 2, 4, 8].map { |gpu_count|
    vcpus = gpu_count * 24
    VmSize.new("b300-#{gpu_count}", "standard", vcpus, vcpus * 100, 0, gpu_count * 216, [1600, 3200], NO_IO_LIMITS, vring_workers(16), false, "x64")
  }).freeze

  # Postgres Global Options
  PostgresFamilyOption = Data.define(:name, :description, :category)
  POSTGRES_FAMILY_OPTIONS = [
    ["standard", "Dedicated CPU", "dedicated"],
    ["hobby", "Shared CPU", "shared"],
    ["m6gd", "General Purpose, Graviton2", "general-purpose"],
    ["m6id", "General Purpose, Intel Xeon", "general-purpose"],
    ["m7gd", "General Purpose, Graviton3", "general-purpose"],
    ["m8gd", "General Purpose, Graviton4", "general-purpose"],
    ["m8id", "General Purpose, Intel Xeon", "general-purpose"],
    ["c6gd", "Compute Optimized, Graviton2", "compute-optimized"],
    ["c6id", "Compute Optimized, Intel Xeon", "compute-optimized"],
    ["c7gd", "Compute Optimized, Graviton3", "compute-optimized"],
    ["c8gd", "Compute Optimized, Graviton4", "compute-optimized"],
    ["c8id", "Compute Optimized, Intel Xeon", "compute-optimized"],
    ["i7i", "Storage Optimized, Intel Xeon", "storage-optimized"],
    ["i7ie", "Storage Optimized, Intel Xeon", "storage-optimized"],
    ["i8g", "Storage Optimized, Graviton4", "storage-optimized"],
    ["i8ge", "Storage Optimized, Graviton4", "storage-optimized"],
    ["r6gd", "Memory Optimized, Graviton2", "memory-optimized"],
    ["r6id", "Memory Optimized, Intel Xeon", "memory-optimized"],
    ["r7gd", "Memory Optimized, Graviton3", "memory-optimized"],
    ["r8gd", "Memory Optimized, Graviton4", "memory-optimized"],
    ["r8id", "Memory Optimized, Intel Xeon", "memory-optimized"],
    ["c4a-standard-lssd", "General Purpose, Google Axion", "general-purpose"],
    ["c4a-highmem-lssd", "Memory Optimized, Google Axion", "memory-optimized"],
    ["c4-standard-lssd", "General Purpose, Intel Xeon", "general-purpose"],
    ["c4-highmem-lssd", "Memory Optimized, Intel Xeon", "memory-optimized"],
    ["c4d-standard-lssd", "General Purpose, AMD EPYC", "general-purpose"],
    ["c4d-highmem-lssd", "Memory Optimized, AMD EPYC", "memory-optimized"],
    ["c3-standard-lssd", "General Purpose, Intel Xeon", "general-purpose"],
    ["c3d-standard-lssd", "General Purpose, AMD EPYC", "general-purpose"],
    ["c3d-highmem-lssd", "Memory Optimized, AMD EPYC", "memory-optimized"],
    ["z3-highmem-standardlssd", "Storage Optimized, Intel Xeon", "storage-optimized"],
    ["z3-highmem-highlssd", "Storage Optimized, Intel Xeon, double storage per vCPU", "storage-optimized"],
    ["z4d-highmem-standardlssd", "Storage Optimized, AMD EPYC", "storage-optimized"],
    ["z4d-highmem-highlssd", "Storage Optimized, AMD EPYC, double storage per vCPU", "storage-optimized"],
    ["n2d-standard", "General Purpose, AMD EPYC, configurable storage", "general-purpose"],
    ["n2d-highmem", "Memory Optimized, AMD EPYC, configurable storage", "memory-optimized"],
  ].to_h { |args| [args[0], PostgresFamilyOption.new(*args)] }.freeze

  PostgresSizeOption = Data.define(:name, :family, :vcpu_count, :memory_gib)
  POSTGRES_SIZE_OPTIONS = [
    ["standard", 2, 8],
    ["standard", 4, 16],
    ["standard", 8, 32],
    ["standard", 16, 64],
    ["standard", 30, 120],
    ["standard", 60, 240],
    ["hobby", 1, 2],
    ["hobby", 2, 4],
    ["c6gd", 2, 4],
    ["c6gd", 4, 8],
    ["c6gd", 8, 16],
    ["c6gd", 16, 32],
    ["c6gd", 32, 64],
    ["c6gd", 48, 96],
    ["c6gd", 64, 128],
    ["c6id", 2, 4],
    ["c6id", 4, 8],
    ["c6id", 8, 16],
    ["c6id", 16, 32],
    ["c6id", 32, 64],
    ["c6id", 48, 96],
    ["c6id", 64, 128],
    ["c7gd", 2, 4],
    ["c7gd", 4, 8],
    ["c7gd", 8, 16],
    ["c7gd", 16, 32],
    ["c7gd", 32, 64],
    ["c7gd", 48, 96],
    ["c7gd", 64, 128],
    ["c8gd", 2, 4],
    ["c8gd", 4, 8],
    ["c8gd", 8, 16],
    ["c8gd", 16, 32],
    ["c8gd", 32, 64],
    ["c8gd", 48, 96],
    ["c8gd", 64, 128],
    ["c8id", 2, 4],
    ["c8id", 4, 8],
    ["c8id", 8, 16],
    ["c8id", 16, 32],
    ["c8id", 32, 64],
    ["c8id", 48, 96],
    ["c8id", 64, 128],
    ["m6id", 2, 8],
    ["m6id", 4, 16],
    ["m6id", 8, 32],
    ["m6id", 16, 64],
    ["m6id", 32, 128],
    ["m6id", 48, 192],
    ["m6id", 64, 256],
    ["m6gd", 2, 8],
    ["m6gd", 4, 16],
    ["m6gd", 8, 32],
    ["m6gd", 16, 64],
    ["m6gd", 32, 128],
    ["m6gd", 48, 192],
    ["m6gd", 64, 256],
    ["m7gd", 2, 8],
    ["m7gd", 4, 16],
    ["m7gd", 8, 32],
    ["m7gd", 16, 64],
    ["m7gd", 32, 128],
    ["m7gd", 48, 192],
    ["m7gd", 64, 256],
    ["m8gd", 2, 8],
    ["m8gd", 4, 16],
    ["m8gd", 8, 32],
    ["m8gd", 16, 64],
    ["m8gd", 32, 128],
    ["m8gd", 48, 192],
    ["m8gd", 64, 256],
    ["m8id", 2, 8],
    ["m8id", 4, 16],
    ["m8id", 8, 32],
    ["m8id", 16, 64],
    ["m8id", 32, 128],
    ["m8id", 48, 192],
    ["m8id", 64, 256],
    ["i8g", 2, 16],
    ["i8g", 4, 32],
    ["i8g", 8, 64],
    ["i8g", 16, 128],
    ["i8g", 32, 256],
    ["i8g", 48, 384],
    ["i8g", 64, 512],
    ["i8g", 96, 768],
    ["i8g", 192, 1536],
    ["i8ge", 2, 16],
    ["i8ge", 4, 32],
    ["i8ge", 8, 64],
    ["i8ge", 12, 96],
    ["i8ge", 24, 192],
    ["i8ge", 48, 384],
    ["i8ge", 72, 576],
    ["i8ge", 96, 768],
    ["i8ge", 192, 1536],
    ["i7i", 2, 16],
    ["i7i", 4, 32],
    ["i7i", 8, 64],
    ["i7i", 16, 128],
    ["i7i", 32, 256],
    ["i7i", 48, 384],
    ["i7i", 64, 512],
    ["i7i", 96, 768],
    ["i7i", 192, 1536],
    ["i7ie", 2, 16],
    ["i7ie", 4, 32],
    ["i7ie", 8, 64],
    ["i7ie", 12, 96],
    ["i7ie", 24, 192],
    ["i7ie", 48, 384],
    ["i7ie", 72, 576],
    ["i7ie", 96, 768],
    ["i7ie", 192, 1536],
    ["r6gd", 1, 8],
    ["r6gd", 2, 16],
    ["r6gd", 4, 32],
    ["r6gd", 8, 64],
    ["r6gd", 16, 128],
    ["r6gd", 32, 256],
    ["r6gd", 48, 384],
    ["r6gd", 64, 512],
    ["r6id", 2, 16],
    ["r6id", 4, 32],
    ["r6id", 8, 64],
    ["r6id", 16, 128],
    ["r6id", 32, 256],
    ["r6id", 48, 384],
    ["r6id", 64, 512],
    ["r7gd", 1, 8],
    ["r7gd", 2, 16],
    ["r7gd", 4, 32],
    ["r7gd", 8, 64],
    ["r7gd", 16, 128],
    ["r7gd", 32, 256],
    ["r7gd", 48, 384],
    ["r7gd", 64, 512],
    ["r8gd", 1, 8],
    ["r8gd", 2, 16],
    ["r8gd", 4, 32],
    ["r8gd", 8, 64],
    ["r8gd", 16, 128],
    ["r8gd", 32, 256],
    ["r8gd", 48, 384],
    ["r8gd", 64, 512],
    ["r8id", 2, 16],
    ["r8id", 4, 32],
    ["r8id", 8, 64],
    ["r8id", 16, 128],
    ["r8id", 32, 256],
    ["r8id", 48, 384],
    ["r8id", 64, 512],
  ].concat(GCP_FAMILY_VM_CONFIG.slice(*GCP_FAMILY_OPTIONS).flat_map { |family, config|
    config[:shapes].keys.map { |vcpu| [family, vcpu, gcp_memory_gib(family, vcpu)] }
  }).to_h do |args|
    name = if AWS_FAMILY_OPTIONS.include?(args[0])
      aws_instance_type_name(args[0], args[1])
    else
      "#{args[0]}-#{args[1]}"
    end

    [name, PostgresSizeOption.new(name, *args)]
  end.freeze

  POSTGRES_LEGACY_SIZE_OPTIONS = POSTGRES_SIZE_OPTIONS.merge([
    ["burstable-1", POSTGRES_SIZE_OPTIONS["hobby-1"]],
    ["burstable-2", POSTGRES_SIZE_OPTIONS["hobby-2"]],
  ].to_h).freeze

  POSTGRES_FAMILY_FALLBACK_CHAINS = [
    ["c6gd", "c7gd", "c8gd"],
    ["c6id", "c8id"],
    ["m6id", "m8id"],
    ["m6gd", "m7gd", "m8gd"],
    ["r6gd", "r7gd", "r8gd"],
    ["r6id", "r8id"],
  ].freeze

  def self.postgres_fallback_candidates(family)
    chain = POSTGRES_FAMILY_FALLBACK_CHAINS.find { it.include?(family) }
    chain ? chain - [family] : []
  end

  def self.postgres_family_rank(family)
    chain = POSTGRES_FAMILY_FALLBACK_CHAINS.find { it.include?(family) }
    chain ? chain.index(family) : -1
  end

  POSTGRES_STORAGE_SIZE_OPTIONS = [16, 32, 64, 128, 256, 512, 1024, 2048, 4096].freeze

  POSTGRES_VERSION_OPTIONS = %w[19 18 17 16].freeze

  POSTGRES_IMAGE_FAMILIES = %w[ubuntu-2204 ubuntu-2604].freeze

  PostgresHaOption = Data.define(:name, :standby_count, :description)
  POSTGRES_HA_OPTIONS = [
    [PostgresResource::HaType::NONE, 0, "No Standbys"],
    [PostgresResource::HaType::ASYNC, 1, "1 Standby"],
    [PostgresResource::HaType::SYNC, 2, "2 Standbys"],
  ].to_h { |args| [args[0], PostgresHaOption.new(*args)] }.freeze

  POSTGRES_LOG_STREAM_OPTIONS = %w[postgres pgbouncer upgrade].freeze
  POSTGRES_LOG_SERVER_ROLE_OPTIONS = %w[primary standby].freeze
  POSTGRES_LOG_LEVEL_OPTIONS = %w[DEBUG INFO WARN ERROR FATAL].freeze
  # How far back Postgres logs can be queried.
  POSTGRES_LOG_MAX_AGE = 7 * 24 * 60 * 60

  AWS_LOCATIONS = ["us-west-2", "us-east-1", "us-east-2", "ap-southeast-2", "eu-west-1", "eu-central-1"].freeze

  KubernetesCPOption = Struct.new(:cp_node_count, :title, :explanation)
  KubernetesCPOptions = [[1, "1 Node", "Single control plane node without resilience"],
    [3, "3 Nodes", "Three control plane nodes with resilience"]].map {
    KubernetesCPOption.new(*it)
  }.freeze
end

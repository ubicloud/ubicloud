# frozen_string_literal: true

class Prog::Minio::RecreateVm < Prog::Base
  subject_is :minio_server

  # MinIO saves a drive's heal tracker about once a minute while a pass walks
  # objects, so a tracker that stopped updating means no pass is running.
  HEAL_IDLE_SECONDS = 10 * 60

  BOOT_IMAGES = %w[debian-13 ubuntu-jammy].freeze

  def self.assemble(minio_server_id, boot_image: nil)
    unless (minio_server = MinioServer[minio_server_id])
      fail "No existing minio server"
    end

    fail "Unsupported boot image" unless boot_image.nil? || BOOT_IMAGES.include?(boot_image)

    pool = minio_server.pool
    servers = JSON.parse(minio_server.client.admin_info.body)["servers"].to_h { [it["endpoint"], it] }
    unless pool.servers(eager: :cluster).all? { server_idle?(servers["#{it.hostname}:9000"]) }
      fail "Minio pool is not healthy"
    end

    DB.transaction do
      pool.lock!
      server_ids = pool.servers_dataset.select(Sequel[:minio_server][:id])
      unless Semaphore.where(strand_id: server_ids, name: "initial_provisioning").empty?
        fail "Another minio server of the pool is in provisioning"
      end

      old_vm = minio_server.vm
      volumes = old_vm.vm_storage_volumes_dataset.order(:disk_index).all
      name = old_vm.name
      old_vm.update(name: "#{name}-old")
      new_vm = Prog::Vm::Nexus.assemble_with_sshable(
        old_vm.project_id,
        sshable_unix_user: old_vm.sshable.unix_user,
        unix_user: old_vm.unix_user,
        location_id: old_vm.location_id,
        name:,
        size: old_vm.display_size,
        arch: old_vm.arch,
        storage_volumes: volumes.map { {size_gib: it.size_gib, track_written: it.track_written} },
        boot_image: boot_image || old_vm.boot_image,
        enable_ip4: true,
        private_subnet_id: minio_server.cluster.private_subnet_id,
        distinct_storage_devices: volumes.map(&:storage_device_id).uniq.length == volumes.length,
        force_host_id: old_vm.vm_host_id,
        keep_ip4: true,
      ).subject
      fail_unless_placeable(new_vm, old_vm)
      old_vm.assigned_vm_address.update(dst_vm_id: new_vm.id)
      minio_server.update(vm_id: new_vm.id)
      # MinioServerNexus does not restart an unavailable server while this is set.
      minio_server.incr_initial_provisioning
      old_vm.incr_destroy

      Strand.create(prog: "Minio::RecreateVm", label: "start", stack: [{"subject_id" => minio_server.id}])
    end
  end

  # MinIO runs a heal pass for every drive of a replaced server, but only the
  # first one clears the healing flag. A later pass still holds the lock of the
  # erasure set, and a recreation that waits on it does so with empty drives, so
  # an idle heal tracker is required as well.
  def self.server_idle?(server)
    return false unless server && server["state"] == "online"

    server["drives"].all? do |drive|
      next false unless drive["state"] == "ok" && !drive["healing"]
      next true unless (last_update = drive.dig("heal_info", "last_update"))

      Time.new(last_update) < Time.now - HEAL_IDLE_SECONDS
    end
  end
  private_class_method :server_idle?

  # The allocator skips a forced host failing these checks. Capacity is not
  # checked: the new vm asks for what the old one releases, which holds only
  # while no other allocation lands on the host in between.
  def self.fail_unless_placeable(new_vm, old_vm)
    vm_host = old_vm.vm_host
    volumes = new_vm.vm_storage_volumes
    uses_machine_image = volumes.any?(&:machine_image_version_id)
    if !uses_machine_image && vm_host.boot_images_dataset.where(name: new_vm.boot_image).exclude(activated_at: nil).empty?
      fail "#{vm_host.ubid} has no activated #{new_vm.boot_image} boot image"
    end
    if vm_host.vhost_block_backends_dataset.exclude(allocation_weight: 0).empty? &&
        vm_host.spdk_installations_dataset.sum(:allocation_weight).to_i.zero?
      fail "#{vm_host.ubid} has no storage backend with a non-zero allocation weight"
    end
    if (uses_machine_image || volumes.any?(&:track_written)) &&
        vm_host.vhost_block_backends_dataset.exclude(allocation_weight: 0).where { version_code >= VhostBlockBackend::MIN_ARCHIVE_SUPPORT_VERSION }.empty?
      fail "#{vm_host.ubid} has no vhost block backend with archive support"
    end
    unless StorageDevice.where(id: old_vm.vm_storage_volumes_dataset.select(:storage_device_id), enabled: false).empty?
      fail "#{vm_host.ubid} has a disabled storage device that the vm uses"
    end
  end
  private_class_method :fail_unless_placeable

  def vm
    @vm ||= minio_server.vm
  end

  label def start
    register_deadline(nil, 30 * 60, message: "finish recreating the vm")
    hop_wait_vm
  end

  label def wait_vm
    nap 5 unless vm.strand.label == "wait"

    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    bud Prog::BootstrapRhizome, {"target_folder" => "minio", "subject_id" => vm.id, "user" => vm.unix_user}

    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(:create_minio_user)
  end

  label def create_minio_user
    vm.sshable.cmd("sudo groupadd -f --system minio-user")
    vm.sshable.cmd("id -u minio-user || sudo useradd --no-create-home --system -g minio-user minio-user")

    hop_setup
  end

  label def setup
    bud Prog::Minio::SetupMinio, {}, :mount_data_disks
    bud Prog::Minio::SetupMinio, {}, :install_minio
    bud Prog::Minio::SetupMinio, {}, :configure_minio

    hop_wait_setup
  end

  label def wait_setup
    reap(:start_minio)
  end

  label def start_minio
    case vm.sshable.cmd("common/bin/daemonizer --check start_minio")
    when "Succeeded"
      vm.sshable.cmd("common/bin/daemonizer --clean start_minio")
      hop_wait_online
    when "Failed", "NotStarted"
      vm.sshable.cmd("common/bin/daemonizer 'systemctl start minio' start_minio")
    end

    nap 1
  end

  label def wait_online
    server_data = minio_server.server_data
    nap 10 unless server_data["state"] == "online" && server_data["drives"].all? { it["state"] == "ok" }

    minio_server.incr_pin_net_threads
    minio_server.incr_configure_metrics
    hop_wait_net_threads_pinned
  end

  # MinioServerNexus clears the semaphore in the same transaction that runs the
  # pin, so a set semaphore means the pin has not succeeded yet. Waiting for it
  # here spends the deadline registered in start, which pages, rather than
  # leaving the nexus to retry a failing command unnoticed.
  label def wait_net_threads_pinned
    nap 10 if minio_server.pin_net_threads_set?(cached: false)

    minio_server.decr_initial_provisioning
    pop "minio server vm is recreated"
  end
end

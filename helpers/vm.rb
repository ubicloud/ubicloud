# frozen_string_literal: true

class Clover
  def authorized_vm(perm: "Vm:view", location_id: nil)
    authorized_object(association: :vms, key: "vm_id", perm:, location_id:)
  end

  # Ignore an explicitly requested refresh this soon after the last one, but
  # always start a new fetch once a result is this stale, requested or not.
  SERIAL_LOG_FETCH_COOLDOWN = 60
  SERIAL_LOG_STALE_AFTER = 60 * 60

  def vm_serial_log(vm, refresh: false)
    rc = vm.most_recent_serial_log
    return vm_fetch_serial_log(vm) unless rc
    return rc if rc.status == "created"

    age = Time.now - rc.run_at
    ((refresh && age >= SERIAL_LOG_FETCH_COOLDOWN) || age >= SERIAL_LOG_STALE_AFTER) ? vm_fetch_serial_log(vm) : rc
  end

  def vm_fetch_serial_log(vm)
    Prog::Vm::RunCommandNexus.assemble(vm_id: vm.id, command: "fetch_serial_log").subject
  end

  def serial_log_fetch_button_attributes(rc)
    return {"disabled" => true} if rc.status == "created"

    retry_at = rc.run_at + SERIAL_LOG_FETCH_COOLDOWN
    return {} unless retry_at > Time.now

    {"disabled" => true, "data-countdown-until" => retry_at.to_i}
  end

  def vm_list
    dataset = dataset_authorize(@project.vms_dataset, "Vm:view")
      .eager(:strand, :semaphores, :assigned_vm_address, :vm_storage_volumes, :location)

    if api?
      dataset = dataset.where(location_id: @location.id) if @location
      paginated_result(dataset, Serializers::Vm)
    else
      @vms = dataset
        .reverse(:created_at)
        .all
      view "vm/index"
    end
  end

  def vm_post(name)
    project = @project
    authorize("Vm:create", project)
    fail Validation::ValidationFailed.new({billing_info: "Project doesn't have valid billing information"}) unless project.has_valid_payment_method?
    check_cutoff

    if api?
      public_key = typecast_params.nonempty_str!("public_key")
      if !public_key.include?(" ") && (ssh_public_key = project.ssh_public_keys_dataset.first(name: public_key))
        public_key = ssh_public_key.public_key
      end
    else
      public_key = if (spk_id = typecast_params.ubid_uuid("ssh_public_key")) && (ssh_public_key = project.ssh_public_keys_dataset.first(id: spk_id))
        ssh_public_key.public_key
      else
        typecast_params.nonempty_str!("public_key")
      end
    end

    assemble_params = typecast_params.convert!(symbolize: true) do |tp|
      tp.nonempty_str(["size", "unix_user", "boot_image", "private_subnet_id", "gpu", "gpu_device", "init_script"])
      tp.pos_int("storage_size")
      tp.int("gpu_count")
      tp.bool("ip4_enabled")
    end
    assemble_params[:enable_ip4] = assemble_params.delete(:ip4_enabled)
    assemble_params.compact!

    # gpu_count and gpu_device replace the deprecated gpu, but the checks
    # below still expect gpu's "count:device" form.
    if (gpu_count = assemble_params.delete(:gpu_count))
      assemble_params[:gpu] = "#{gpu_count}:#{assemble_params.delete(:gpu_device)}"
    elsif assemble_params.key?(:gpu_device)
      fail Validation::ValidationFailed.new({gpu_count: "gpu_count is required with gpu_device"})
    end

    # Web-only: translate the MI sentinel into "<name>@latest". API/CLI
    # callers pass boot_image="name@version" directly; if they pass the
    # sentinel, it falls through to validate_boot_image as an invalid name.
    if web? && assemble_params[:boot_image] == "__machine_image"
      machine_image = typecast_params.nonempty_str("machine_image")
      fail Validation::ValidationFailed.new({machine_image: "Pick a machine image"}) unless machine_image
      assemble_params[:boot_image] = "#{machine_image}@latest"
    end

    # Any boot_image containing "@" refers to a machine image. Verify the
    # user can view a matching MI in @location. Version validity is checked
    # downstream by Vm::Nexus.assemble; we only need the auth check here.
    # Covers both web (sentinel-translated) and api/cli (direct) submissions.
    if assemble_params[:boot_image]&.include?("@")
      mi_name = assemble_params[:boot_image].split("@", 2).first
      unless dataset_authorize(@project.machine_images_dataset, "MachineImage:view").first(location_id: @location.id, name: mi_name, arch: "x64")
        key = web? ? :machine_image : :boot_image
        fail Validation::ValidationFailed.new({key => "Selected machine image is not available"})
      end
    end

    # Generally parameter validation is handled in progs while creating resources.
    # Since Vm::Nexus both handles VM creation requests from user and also Postgres
    # service, moved the boot_image validation here to not allow users to pass
    # postgres image as boot image while creating a VM.
    if assemble_params[:boot_image]
      Validation.validate_boot_image(assemble_params[:boot_image])
    end

    # Same as above, moved the size validation here to not allow users to
    # pass gpu instance while creating a VM.
    if assemble_params[:size]
      parsed_size = (Option::VmSizes.find { it.dedicated && it.name == assemble_params[:size] } if @location.dedicated) ||
        Validation.validate_vm_size(assemble_params[:size], "x64", only_visible: true)
    end

    if parsed_size&.gpu_count
      gpu = "#{parsed_size.gpu_count}:#{parsed_size.gpu_device}"
      unless assemble_params.fetch(:gpu, gpu) == gpu
        fail Validation::ValidationFailed.new({gpu: "#{parsed_size.name} virtual machines have the GPUs #{gpu}"})
      end
      assemble_params[:gpu] = gpu
      storage_size = Validation.validate_vm_storage_size(parsed_size.name, "x64", assemble_params.delete(:storage_size) || parsed_size.storage_size_options.first)
      assemble_params[:storage_volumes] = Array.new(parsed_size.gpu_count) { {size_gib: storage_size, encrypted: true} }
      assemble_params[:distinct_storage_devices] = true
    elsif assemble_params[:storage_size]
      storage_size = Validation.validate_vm_storage_size(assemble_params[:size] || Prog::Vm::Nexus::DEFAULT_SIZE, "x64", assemble_params[:storage_size])
      assemble_params[:storage_volumes] = [{size_gib: storage_size, encrypted: true}]
      assemble_params.delete(:storage_size)
    end

    if assemble_params[:gpu]
      gpu_count, gpu_device = Validation.validate_vm_gpu(assemble_params[:gpu], @location.name, project, parsed_size, require_gpu_size: @location.dedicated)
      assemble_params[:gpu_count] = gpu_count
      assemble_params[:gpu_device] = gpu_device
      assemble_params.delete(:gpu)
    end

    if (ps_id = assemble_params[:private_subnet_id])
      if web? && ps_id.start_with?("new-")
        assemble_params[:private_subnet_id] = nil
        ps_name = typecast_params.nonempty_str!("new_private_subnet_name")
        unless ps_name.match(Validation::ALLOWED_NAME_PATTERN)
          fail Validation::ValidationFailed.new({new_private_subnet_name: "Name must only contain lowercase letters, numbers, and hyphens and have max length 63."})
        end

        assemble_params[:new_private_subnet_name] = ps_name
      elsif (ps = authorized_private_subnet(location_id: @location.id))
        assemble_params[:private_subnet_id] = ps.id
      else
        fail Validation::ValidationFailed.new({private_subnet_id: "Private subnet with the given id \"#{ps_id}\" is not found in the location \"#{@location.display_name}\""})
      end
    end

    if project.dedicated_location_ids_dataset.where(id: @location.id).empty?
      requested_vm_vcpu_count = parsed_size.nil? ? 2 : parsed_size.vcpus
      Validation.validate_vcpu_quota(project, "VmVCpu", requested_vm_vcpu_count)
    end

    vm = nil
    DB.transaction do
      vm = Prog::Vm::Nexus.assemble(
        public_key,
        project.id,
        name:,
        location_id: @location.id,
        **assemble_params,
      ).subject
      audit_log(vm, "create")
    end

    if api?
      Serializers::Vm.serialize(vm, {detailed: true})
    else
      flash["notice"] = "'#{name}' will be ready in a few minutes"
      request.redirect vm
    end
  end

  def generate_vm_options
    options = OptionTreeGenerator.new

    @show_gpu = typecast_params.bool("show_gpu")
    @show_gpu = false unless @project.get_ff_gpu_vm
    # @show_gpu:
    # true: Only show options valid for GPU configurations
    # false: Do not show GPU options
    # nil: Show GPU options, but also show options not valid for GPU configurations

    visible_location_names = @project.visible_location_names

    if @show_gpu != false
      available_gpus = DB[:pci_device]
        .join(:vm_host, id: :vm_host_id)
        .join(:location, id: :location_id)
        .where(device_class: ["0300", "0302"], vm_id: nil)
        .where(Sequel.|([:visible], name: visible_location_names))
        .where(VmHost.available_to_project(@project.id))
        .group_and_count(:vm_host_id, :name, :device)
        .from_self
        .select_group { [name.as(:location_name), device] }
        .select_append { max(:count).as(:max_count) }
        .all.filter { !!BillingRate.from_resource_properties("Gpu", it[:device], it[:location_name]) }

      gpu_counts = [1, 2, 4, 8]
      gpu_options = available_gpus.map { it[:device] }.uniq.flat_map { |x| gpu_counts.map { |i| "#{i}:#{x}" } }
      gpu_availability = available_gpus.each_with_object({}) do |entry, hash|
        hash[entry[:location_name]] ||= {}
        hash[entry[:location_name]][entry[:device]] = entry[:max_count]
      end
      gpu_locations = gpu_availability.keys

      if @show_gpu
        if gpu_locations.empty? && web?
          flash["error"] = "Unfortunately, no virtual machines with GPUs are currently available."
          request.redirect @project, "/vm/create"
        end

        location_family_check = lambda do |location, family|
          !gpu_locations.include?(location.name) || family == "burstable"
        end
      end
    end

    options.add_option(name: "name")
    options.add_option(name: "location", values: Option.locations(visible_location_names:)) do |location|
      !@show_gpu || gpu_locations.include?(location.name)
    end

    subnets = dataset_authorize(@project.private_subnets_dataset, "PrivateSubnet:view").map {
      {
        location_id: it.location_id,
        value: it.ubid,
        display_name: it.name,
      }
    }
    Option.locations(visible_location_names:).each do |location|
      subnets << {
        location_id: location.id,
        value: "new-#{location.ubid}",
        display_name: "New Private Subnet",
      }
    end
    options.add_option(name: "private_subnet_id", values: subnets, parent: "location") do |location, private_subnet|
      private_subnet[:location_id] == location.id
    end

    options.add_option(name: "ip4_enabled", values: ["1"], parent: "location")

    options.add_option(name: "family", values: Option.families.map(&:name), parent: "location") do |location, family|
      next false if location_family_check&.call(location, family)

      !!BillingRate.from_resource_properties("VmVCpu", family, location.name)
    end

    gpu_size_devices = Option::VmSizes.filter_map(&:gpu_device).uniq
    options.add_option(name: "size", values: Option::VmSizes.select { it.visible || it.dedicated }.map(&:display_name), parent: (@show_gpu == false) ? "family" : "gpu") do |location, family, *gpu, size|
      vm_size = Option::VmSizes.find { it.display_name == size && it.arch == "x64" }
      next false unless vm_size.family == family
      next false if vm_size.dedicated && !location.dedicated

      if vm_size.gpu_count
        gpu == ["#{vm_size.gpu_count}:#{vm_size.gpu_device}"]
      else
        !(location.dedicated && gpu_size_devices.include?(gpu.first.to_s.split(":", 2).last))
      end
    end

    options.add_option(name: "storage_size", values: ["10", "20", "40", "80", "160", "320", "600", "640", "800", "1200", "1600", "2400", "3200"], parent: "size") do |location, family, *, size, storage_size|
      vm_size = Option::VmSizes.find { it.display_name == size && it.arch == "x64" }
      vm_size.storage_size_options.include?(storage_size.to_i)
    end

    if @show_gpu != false
      base_gpu_options = @show_gpu ? [] : ["0:"]
      options.add_option(name: "gpu", values: base_gpu_options + gpu_options, parent: "family") do |location, family, gpu|
        gpu_count, device = gpu.split(":", 2)
        gpu_count = gpu_count.to_i
        device_availability = gpu_availability.dig(location.name, device)
        next true if gpu_count == 0

        family == "standard" &&
          !!BillingRate.from_resource_properties("Gpu", device, location.name) &&
          device_availability &&
          device_availability >= gpu_count
      end
    end

    boot_images = Option::BootImages.map(&:name)
    boot_images.reject! { it.start_with?("gpu-") } unless @show_gpu != false

    # VM create is currently x64-only, so only surface x64 MIs.
    machine_image_options = dataset_authorize(@project.machine_images_dataset, "MachineImage:view")
      .exclude(latest_version_id: nil)
      .where(arch: "x64")
      .map { |mi| {location_id: mi.location_id, value: mi.name, display_name: "#{mi.name}@latest"} }

    boot_images << "__machine_image" if machine_image_options.any?
    options.add_option(name: "boot_image", values: boot_images, parent: "location") do |location, bi|
      bi != "__machine_image" || machine_image_options.any? { |mi| mi[:location_id] == location.id }
    end

    if machine_image_options.any?
      options.add_option(name: "machine_image", values: machine_image_options, parent: "location") do |location, mi|
        mi[:location_id] == location.id
      end
    end

    options.add_option(name: "unix_user")
    options.add_option(name: "ssh_public_key", values: @project.ssh_public_keys)
    options.add_option(name: "public_key")
    options.add_option(name: "init_script")

    options.serialize
  end
end

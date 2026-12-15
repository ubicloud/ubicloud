# frozen_string_literal: true

class PostgresResource < Sequel::Model
  module Metal
    def self.available_families_and_sizes(_location, _project)
      Set.new(
        Option::POSTGRES_SIZE_OPTIONS.filter_map { |name, opt| [opt.family, name] if opt.family == "standard" || opt.family == "hobby" },
      )
    end

    def self.storage_sizes(_location, family, vcpu_count)
      min_storage = (vcpu_count >= 30) ? 1024 : vcpu_count * 32
      min_storage /= 2 if family == "hobby"
      [min_storage, min_storage * 2, min_storage * 4]
    end

    private

    def metal_private_dns_records
      vm = representative_server.vm
      {A: vm.private_ipv4_string, AAAA: vm.private_ipv6_string}
    end

    def metal_boot_image(pg_version, arch, family)
      "postgres-#{family}"
    end

    def metal_upgrade_candidate_server
      target_family_standbys
        .select { |server| server.vm.vm_storage_volumes.filter { it.boot }.any? { it.boot_image.version >= UPGRADE_IMAGE_MIN_VERSIONS.dig(server.image_family, target_version) } }
        .max_by(&:created_at)
    end

    def metal_use_separate_management_nic?
      false
    end

    def metal_ensure_management_subnet
    end

    def metal_management_nic_use_eip?
      true
    end

    def metal_mgmt_ssh_via_user_security_group?
      true
    end

    def metal_lockout_mechanisms
      ["pg_stop", "hba", "host_routing"].freeze
    end

    def metal_new_server_exclusion_filters
      # If the server is in leaseweb, we don't have multiple DCs, that's
      # why we return an empty list of data centers.
      return ServerExclusionFilters.new(exclude_host_ids: [], exclude_data_centers: [], exclude_availability_zones: [], availability_zone: nil, availability_zone_required: false) if Config.allow_unspread_servers
      return ServerExclusionFilters.new(exclude_host_ids: Array(representative_server.vm.vm_host_id), exclude_data_centers: [], exclude_availability_zones: [], availability_zone: nil, availability_zone_required: false) if location.provider == HostProvider::LEASEWEB_PROVIDER_NAME

      active_vm_ids = servers.reject { |s| s.needs_recycling? || s.destroy_set? }.map(&:vm_id)
      active_hosts = VmHost.where(id: Vm.where(id: active_vm_ids).select(:vm_host_id))

      # The host of an unavailable server may be down, so don't reuse it.
      unavailable_vm_ids = servers.select(&:recycle_unavailable_server_set?).map(&:vm_id)
      excluded_hosts = VmHost.where(id: Vm.where(id: active_vm_ids + unavailable_vm_ids).select(:vm_host_id))

      # Servers can only be spread across data centers if the location has
      # more than one. Otherwise, spread them across hosts. COUNT ignores
      # NULL, the data center of hosts whose provider has no API to pull it.
      if VmHost.where(location_id:).get { count(:data_center).distinct } > 1
        # A NULL in the list would make NOT IN exclude every host, so exclude
        # the host itself if its data center is not known.
        exclude_host_ids = excluded_hosts.where(data_center: nil).select_map(:id)
        exclude_data_centers = active_hosts.exclude(data_center: nil).distinct.select_map(:data_center)
      else
        exclude_host_ids = excluded_hosts.select_map(:id)
        exclude_data_centers = []
      end

      ServerExclusionFilters.new(exclude_host_ids:, exclude_data_centers:, exclude_availability_zones: [], availability_zone: nil, availability_zone_required: false)
    end
  end
end

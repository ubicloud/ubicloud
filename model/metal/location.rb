# frozen_string_literal: true

class Location < Sequel::Model
  module Metal
    private

    def metal_azs
      raise "azs is only valid for aws locations"
    end

    def metal_scheduled_maintenance_events
      {}
    end

    def metal_enable_vpp_subnets
      DB.transaction do
        lock!(:no_key_update)
        blockers = vpp_switch_blockers
        fail CloverError.new(400, "InvalidRequest", "Cannot enable VPP subnets in #{name}: #{blockers.join("; ")}") unless blockers.empty?
        update(vpp_subnets: true)
      end
    end

    def metal_disable_vpp_subnets
      DB.transaction do
        lock!(:no_key_update)
        unless PrivateSubnet.where(location_id: id, vpp: true).empty?
          fail CloverError.new(400, "InvalidRequest", "Cannot disable VPP subnets in #{name}: it still has VPP subnets")
        end
        update(vpp_subnets: false)
      end
    end

    def vpp_switch_blockers
      return ["no VPP version can serve subnets yet"] if Prog::SetupVpp::TRAFFIC_VERSIONS.empty?
      return ["runner VMs do not use private networking"] if id == Location::GITHUB_RUNNERS_ID
      VmHost.where(location_id: id).vpp_subnet_blockers
    end
  end
end

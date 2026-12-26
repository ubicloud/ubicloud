# frozen_string_literal: true

class Serializers::PostgresPool < Serializers::Base
  def self.serialize_internal(pool, options = {}.freeze)
    ready_count = pool.ready_resources.size

    {
      id: pool.ubid,
      location: pool.display_location,
      vm_size: pool.vm_size,
      version: pool.version,
      size: pool.size,
      ready_count:,
      provisioning_count: pool.live_resources.size - ready_count,
      created_at: pool.created_at.iso8601,
    }
  end
end

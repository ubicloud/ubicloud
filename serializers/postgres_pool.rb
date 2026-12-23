# frozen_string_literal: true

class Serializers::PostgresPool < Serializers::Base
  def self.serialize_internal(pool, options = {}.freeze)
    ready_count = pool.associations.key?(:ready_resources) ? pool.ready_resources.size : pool.ready_resources_dataset.count
    live_count = pool.associations.key?(:live_resources) ? pool.live_resources.size : pool.live_resources_dataset.count

    {
      id: pool.ubid,
      location: pool.display_location,
      vm_size: pool.vm_size,
      version: pool.version,
      size: pool.size,
      ready_count:,
      provisioning_count: [live_count - ready_count, 0].max,
      created_at: pool.created_at.iso8601,
    }
  end
end

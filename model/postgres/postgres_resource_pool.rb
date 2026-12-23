# frozen_string_literal: true

require_relative "../../model"

class PostgresResourcePool < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :project, read_only: true
  many_to_one :location, read_only: true
  one_to_many :postgres_resources, key: :pool_id, read_only: true
  one_to_many :live_resources, class: :PostgresResource, key: :pool_id, read_only: true, &:not_destroying
  one_to_many :ready_resources, class: :PostgresResource, key: :pool_id, read_only: true, &:pool_ready

  plugin ResourceMethods
  plugin SemaphoreMethods, :destroy
  include ObjectTag::Cleanup

  dataset_module Pagination

  def schedule_strand
    Strand.where(id:, label: "wait").update(schedule: Strand::SCHEDULE_NO_LATER_THAN_NOW)
  end

  def self.generate_postgres_pool_options(project)
    options = OptionTreeGenerator.new
    sizes_by_location = {}

    options.add_option(name: "location", values: PostgresResource.postgres_locations(project).select(&:aws?))
    options.add_option(name: "family", values: Option::POSTGRES_FAMILY_OPTIONS.keys, parent: "location") do |location, family|
      (sizes_by_location[location.name] ||= PostgresResource.available_families_and_sizes(location, project)).any? { |f, _| f == family }
    end
    options.add_option(name: "vm_size", values: Option::POSTGRES_SIZE_OPTIONS.keys, parent: "family") do |location, family, vm_size|
      sizes_by_location[location.name].include?([family, vm_size])
    end
    options.add_option(name: "version", values: Option::POSTGRES_VERSION_OPTIONS)
    options.add_option(name: "size")

    options.serialize
  end

  def display_location
    location.display_name
  end

  def name
    "#{display_location} #{vm_size} v#{version}"
  end

  def path
    "/location/#{display_location}/postgres-pool/#{ubid}"
  end

  def size_option
    Option::POSTGRES_SIZE_OPTIONS[vm_size]
  end

  # Locks the returned resource, so concurrent claims skip it and the pool
  # strand cannot destroy it until the claim commits.
  def pick_resource(target_storage_size_gib:, target_image_family:)
    ds = ready_resources_dataset
      .where(target_vm_size: vm_size, target_version: version, target_storage_size_gib:, target_image_family:, user_config: Sequel.pg_jsonb({}))
      .order(:created_at)
      .for_no_key_update
      .skip_locked

    rejected = []
    while (pg = ds.exclude(id: rejected).first)
      if Semaphore.where(strand_id: pg.id, name: %w[destroy destroying]).empty? && pg.customer_firewall && !pg.needs_convergence?
        return pg
      end
      rejected << pg.id
    end
  end
end

# Table: postgres_resource_pool
# Columns:
#  id               | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(726)
#  project_id       | uuid                     | NOT NULL
#  location_id      | uuid                     | NOT NULL
#  vm_size          | text                     | NOT NULL
#  version          | text                     | NOT NULL
#  hostname_version | text                     | NOT NULL
#  size             | integer                  | NOT NULL
#  created_at       | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
# Indexes:
#  postgres_resource_pool_pkey                                     | PRIMARY KEY btree (id)
#  postgres_resource_pool_project_id_location_id_vm_size_versi_key | UNIQUE btree (project_id, location_id, vm_size, version, hostname_version)
# Check constraints:
#  postgres_resource_pool_hostname_version_check | (hostname_version = ANY (ARRAY['v1'::text, 'v2'::text, 'v3'::text]))
#  postgres_resource_pool_size_check             | (size >= 0)
# Foreign key constraints:
#  postgres_resource_pool_location_id_fkey | (location_id) REFERENCES location(id)
#  postgres_resource_pool_project_id_fkey  | (project_id) REFERENCES project(id)
# Referenced By:
#  postgres_resource | postgres_resource_pool_id_fkey | (pool_id) REFERENCES postgres_resource_pool(id)

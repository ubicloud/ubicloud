# frozen_string_literal: true

require_relative "../../model"

class GithubInstallation < Sequel::Model
  many_to_one :project
  one_to_many :runners, key: :installation_id, class: :GithubRunner, remover: nil, clearer: nil, is_used: true
  one_to_many :repositories, key: :installation_id, class: :GithubRepository, read_only: true, is_used: true
  one_to_many :custom_labels, class: :GithubCustomLabel, key: :installation_id, read_only: true
  many_to_many :cache_entries, join_table: :github_repository, right_key: :id, right_primary_key: :repository_id, left_key: :installation_id, class: :GithubCacheEntry, read_only: true
  many_to_many :private_subnets, join_table: :github_installation_private_subnet, remover: nil, clearer: nil,
    adder: proc { |private_subnet| DB[:github_installation_private_subnet].insert(github_installation_id: id, private_subnet_id: private_subnet.id, location_id: private_subnet.location_id) }
  one_to_many :active_workflow_runs, key: :installation_id, class: :GithubActiveWorkflowRun, read_only: true
  one_to_many :completed_workflow_runs, key: :installation_id, class: :GithubCompletedWorkflowRun, read_only: true
  one_to_many :completed_workflow_jobs, key: :installation_id, class: :GithubCompletedWorkflowJob, read_only: true

  plugin :association_dependencies, custom_labels: :destroy

  plugin ResourceMethods
  dataset_module Pagination

  CREATED_AT_CUTOFF = Time.utc(2000)

  def self.with_github_installation_id(installation_id)
    first(installation_id:) { created_at > CREATED_AT_CUTOFF }
  end

  def total_active_runner_vcpus
    runners_dataset.total_active_runner_vcpus
  end

  def total_runner_amount(begin_time, end_time)
    BillingRecord
      .where(project_id:)
      .where(Sequel.|({resource_id: id}, {resource_id: repositories_dataset.select(:id)}))
      .total_amount_by_rate(billing_rate_id: Github::MINUTE_BILLING_RATE_IDS, begin_time:, end_time:)
      .sum { |billing_rate_id, total_amount| total_amount * BillingRate.from_id(billing_rate_id)["unit_price"] }
  end

  def free_runner_upgrade?(at = Time.now)
    free_runner_upgrade_expires_at&.>(at)
  end

  def free_runner_upgrade_expires_at
    if (upgrade_until = project.get_ff_free_runner_upgrade_until)
      Time.new(upgrade_until)
    end
  end

  def family_filter
    allocator_preferences["family_filter"] || ["standard"]
  end

  def premium_runner_enabled?
    family_filter.include?("premium")
  end

  def has_billing_info?
    project_dataset.get(:billing_info_id) != nil
  end

  def client(**)
    Github.installation_client(installation_id, **)
  end

  def destroy_private_subnets
    private_subnets.each do |subnet|
      subnet.firewalls_dataset.destroy
    end
    PrivateSubnet.incr_destroy(private_subnets_dataset.select(:id))
  end

  def cache_storage_gib
    @cache_storage_gib ||= [project.effective_quota_value("GithubRunnerCacheStorage"), premium_runner_enabled? ? 100 : 0].max
  end

  def us_only?
    allocator_preferences["location_filter"] == [Location::LEASEWEB_WDC02_ID]
  end

  def preferred_cache_location
    "enam" if us_only?
  end
end

# Table: github_installation
# Columns:
#  id                    | uuid                     | PRIMARY KEY
#  installation_id       | bigint                   | NOT NULL
#  name                  | text                     | NOT NULL
#  type                  | text                     | NOT NULL
#  project_id            | uuid                     |
#  cache_enabled         | boolean                  | NOT NULL DEFAULT true
#  use_docker_mirror     | boolean                  | NOT NULL DEFAULT false
#  allocator_preferences | jsonb                    | NOT NULL DEFAULT '{"family_filter": ["premium", "standard"]}'::jsonb
#  created_at            | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  cache_scope_protected | boolean                  | NOT NULL DEFAULT true
#  github_created_at     | timestamp with time zone |
# Indexes:
#  github_installation_pkey                  | PRIMARY KEY btree (id)
#  github_installation_installation_id_index | UNIQUE btree (installation_id)
#  github_installation_project_id_index      | btree (project_id)
# Foreign key constraints:
#  github_installation_project_id_fkey | (project_id) REFERENCES project(id)
# Referenced By:
#  github_active_workflow_run         | github_active_workflow_run_installation_id_fkey                | (installation_id) REFERENCES github_installation(id)
#  github_custom_label                | github_custom_label_installation_id_fkey                       | (installation_id) REFERENCES github_installation(id)
#  github_installation_private_subnet | github_installation_private_subnet_github_installation_id_fkey | (github_installation_id) REFERENCES github_installation(id)
#  github_repository                  | github_repository_installation_id_fkey                         | (installation_id) REFERENCES github_installation(id)
#  github_runner                      | github_runner_installation_id_fkey                             | (installation_id) REFERENCES github_installation(id)

# frozen_string_literal: true

require_relative "../model"

class Project < Sequel::Model
  one_to_many :access_control_entries, read_only: true
  one_to_many :subject_tags, order: :name, read_only: true
  one_to_many :action_tags, order: :name, read_only: true
  one_to_many :object_tags, order: :name, read_only: true
  many_to_one :billing_info
  one_to_many :usage_alerts, read_only: true
  one_to_many :github_installations, read_only: true
  many_to_many :github_runners, join_table: :github_installation, right_key: :id, right_primary_key: :installation_id, read_only: true

  many_to_many :accounts, join_table: :access_tag, right_key: :hyper_tag_id
  many_to_many :nics, join_table: :private_subnet, right_key: :id, right_primary_key: :private_subnet_id, read_only: true
  one_to_many :vms, read_only: true
  one_to_many :minio_clusters, read_only: true
  one_to_many :private_subnets, read_only: true
  one_to_many :private_link_services, read_only: true
  one_to_many :postgres_resources, read_only: true
  one_to_many :firewalls, read_only: true
  one_to_many :load_balancers, read_only: true
  one_to_many :inference_endpoints, read_only: true
  one_to_many :kubernetes_clusters, read_only: true
  one_to_many :machine_images, read_only: true
  one_to_many :machine_image_stores, read_only: true
  one_to_many :ssh_public_keys, order: :name, remover: nil, clearer: nil

  RESOURCE_ASSOCIATIONS = %i[vms minio_clusters private_subnets postgres_resources firewalls load_balancers kubernetes_clusters github_runners github_installations]

  SERVICE_PROJECT_ID_CONFIGS = %i[
    api_metrics_service_project_id
    control_plane_metrics_service_project_id
    dns_service_project_id
    github_runner_service_project_id
    inference_endpoint_service_project_id
    kubernetes_service_project_id
    load_balancer_service_project_id
    machine_images_service_project_id
    minio_service_project_id
    monitoring_service_project_id
    parseable_service_project_id
    postgres_service_project_id
    victoria_metrics_service_project_id
  ].freeze

  def self.service_project?(id)
    SERVICE_PROJECT_ID_CONFIGS.any? do
      sp_id = Config.send(it)
      sp_id && sp_id == id
    end
  end

  # Only used for #has_resources?, which is only used for project deletion,
  # and we allow deleting projects with github installations, since
  # Project#soft_delete removes the github installation.
  RESOURCE_ASSOCIATION_DATASET_METHODS = (RESOURCE_ASSOCIATIONS - [:github_installations]).map { :"#{it}_dataset" }

  one_to_many :invoices, order: Sequel.desc(:created_at), read_only: true
  one_to_many :quotas, class: :ProjectQuota, remover: nil, clearer: nil
  one_to_many :invitations, class: :ProjectInvitation, remover: nil, clearer: nil
  one_to_many :api_keys, key: :owner_id, conditions: {owner_table: "project"}, read_only: true
  one_to_many :locations, read_only: true
  one_to_many :active_resource_discounts, class: :ResourceDiscount, read_only: true do |ds|
    ds.active_during(Sequel::CURRENT_TIMESTAMP, Sequel::CURRENT_TIMESTAMP)
  end
  one_to_many :active_resource_credits, class: :ResourceCredit, order: [:active_from, :created_at], remover: nil, clearer: nil do |ds|
    ds.active_during(Sequel::CURRENT_TIMESTAMP, Sequel::CURRENT_TIMESTAMP)
  end
  many_to_many :payment_methods, join_table: :billing_info, left_primary_key: :billing_info_id, left_key: :id, right_key: :id, right_primary_key: :billing_info_id, read_only: true

  dataset_module Pagination

  dataset_module do
    def first_project_with_resources
      all = self.all
      RESOURCE_ASSOCIATIONS.each do
        if (obj = Project.association_reflection(it).associated_class.first(project: all))
          return obj.project
        end
      end

      nil
    end

    def where_sole_admin_is(account)
      account_array = Sequel.pg_array([account.id], :uuid)
      project_id = Sequel[:project][:id]
      ds = select(project_id)
        .from_self(alias: :project)
        .join(:subject_tag, project_id: :id, name: "Admin")
        .join(:applied_subject_tag, tag_id: :id)
        .join(:access_tag, hyper_tag_id: :subject_id, project_id:)
        .select_group(project_id)
        .having { {array_agg(:hyper_tag_id) => account_array} }
      where(project_id => ds)
    end
  end

  plugin :association_dependencies,
    access_control_entries: :destroy,
    accounts: :nullify,
    action_tags: :destroy,
    api_keys: :destroy,
    billing_info: :destroy,
    github_installations: :destroy,
    invitations: :destroy,
    locations: :destroy,
    object_tags: :destroy,
    quotas: :destroy,
    ssh_public_keys: :destroy,
    subject_tags: :destroy

  plugin ResourceMethods, define_project_id_match: false

  def project_id_match?(project_id)
    id == project_id
  end

  def has_valid_payment_method?
    return true unless Config.stripe_secret_key
    return true unless payment_methods_dataset.empty?
    return true unless active_resource_discounts_dataset
      .where(resource_id: nil, resource_type: nil, resource_family: nil, location: nil, byoc: nil, discount_percent: 100)
      .empty?
    return true if billing_info && !active_resource_credits_dataset
      .remaining
      .empty?
    false
  end

  def verify_by_payment(amount)
    update(reputation: "verified") if amount > 5
  end

  def default_location
    location_max_capacity = DB[:vm_host]
      .join(:location, id: :location_id)
      .where(allocation_state: "accepting")
      .select_group(:location_id)
      .reverse { sum(Sequel[:total_cores] - Sequel[:used_cores]) }
      .single_value

    cond = location_max_capacity ? {id: location_max_capacity} : {visible: true}
    Location[cond].display_name
  end

  def disassociate_subject(subject_id)
    DB[:applied_subject_tag].where(tag_id: subject_tags_dataset.select(:id), subject_id:).delete
    AccessControlEntry.where(project_id: id, subject_id:).destroy
  end

  def path
    "/project/#{ubid}"
  end

  def sole_admin?(account)
    !this.where_sole_admin_is(account).empty?
  end

  # Returns the MachineImageStore to use for the given location, falling
  # back to the platform default store if the project has none of its own.
  def machine_image_store_for(location_id)
    machine_image_stores_dataset.first(location_id:) ||
      MachineImageStore.first(project_id: Config.machine_images_service_project_id, location_id:)
  end

  def has_resources?
    RESOURCE_ASSOCIATION_DATASET_METHODS.any? { !send(it).empty? }
  end

  def insert_project_discount_code(discount)
    hash = ProjectDiscountCode.dataset.returning.insert(
      id: ProjectDiscountCode.generate_uuid,
      project_id: id,
      discount_code_id: discount.id,
    ).first
    ProjectDiscountCode.call(hash)
  end

  def soft_delete
    DB.transaction do
      DB[:access_tag].where(project_id: id).delete
      access_control_entries_dataset.destroy
      %w[subject action object].freeze.each do |tag_type|
        dataset = send(:"#{tag_type}_tags_dataset")
        DB[:"applied_#{tag_type}_tag"].where(tag_id: dataset.select(:id)).delete
        dataset.destroy
      end
      DB.ignore_duplicate_queries do
        github_installations.each { Prog::Github::DestroyGithubInstallation.assemble(it) }
      end

      # We still keep the project object for billing purposes.
      # These need to be cleaned up manually once in a while.
      # Don't forget to clean up billing info and payment methods.
      update(visible: false)
    end
  end

  def active?
    visible && accounts_dataset.exclude(suspended_at: nil).empty?
  end

  def cutoff?
    return false unless cutoff_at
    now = Time.now.utc
    cutoff_at > Time.utc(now.year, now.month)
  end

  def current_invoice(since: nil, end_time: Time.now.utc, discounts_and_credits_hashes: nil, billing_info: nil, amount_billed_scale: 1)
    begin_time = since || invoices_dataset.where(Sequel[:end_time] < end_time).get(:end_time) || Time.utc(end_time.year, end_time.month)

    if (invoice = InvoiceGenerator.new(begin_time, end_time, project_ids: [id], discounts_and_credits_hashes:, billing_info:, amount_billed_scale:).run.first)
      return invoice
    end

    content = {
      "invoice_version" => 2,
      "resources" => [],
      "subtotal" => 0.0,
      "credit" => 0.0,
      "credits" => [],
      "discount" => 0.0,
      "discounts" => [],
      "cost" => 0.0,
    }

    Invoice.new(project_id: id, content:, begin_time:, end_time:, created_at: end_time, status: "current")
  end

  def projected_invoice(now: Time.now.utc, billing_info: nil)
    month = Date.new(now.year, now.month)
    begin_time, end_time = [month, month >> 1].map { Time.utc(it.year, it.month) }
    amount_billed_scale = InvoiceGenerator.amount_billed_scale(begin_time, end_time, now:)
    current_invoice(since: begin_time, end_time:, billing_info:, amount_billed_scale:)
  end

  def current_resource_usage(resource_type)
    case resource_type
    when "VmVCpu" then vms_dataset.exclude(location_id: dedicated_location_ids_dataset).sum(:vcpus) || 0
    when "GithubRunnerVCpu" then GithubRunner.where(installation_id: github_installations_dataset.select(:id)).exclude(Sequel.like(Sequel[:github_runner][:label], "%-arm%")).metal_active_runner_vcpus
    when "GithubRunnerVCpuArm" then GithubRunner.where(installation_id: github_installations_dataset.select(:id)).where(Sequel.like(Sequel[:github_runner][:label], "%-arm%")).metal_active_runner_vcpus
    when "GithubRunnerVCpuAws" then GithubRunner.where(installation_id: github_installations_dataset.select(:id)).exclude(Sequel.like(Sequel[:github_runner][:label], "%-arm%")).aws_active_runner_vcpus
    when "GithubRunnerVCpuArmAws" then GithubRunner.where(installation_id: github_installations_dataset.select(:id)).where(Sequel.like(Sequel[:github_runner][:label], "%-arm%")).aws_active_runner_vcpus
    when "PostgresVCpu" then postgres_resources_dataset.association_join(servers: :vm).sum(:vcpus) || 0
    when "KubernetesVCpu" then kubernetes_clusters_dataset.select(Sequel[:kubernetes_cluster][:cp_node_count].as(:node_count), Sequel[:kubernetes_cluster][:target_node_size])
      .union(kubernetes_clusters_dataset.association_join(:nodepools).select(:node_count, Sequel[:nodepools][:target_node_size]), all: true)
      .all.sum { it[:node_count] * Validation.validate_vm_size(it[:target_node_size], "x64").vcpus } || 0
    when "MachineImageVersion" then MachineImageVersion.where(machine_image_id: machine_images_dataset.select(:id)).count
    else
      raise "Unknown resource type: #{resource_type}"
    end
  end

  def effective_quota_value(resource_type)
    DB.ignore_duplicate_queries do
      default_quota = ProjectQuota.default_quotas[resource_type]
      override_quota_value = quotas_dataset.first(quota_id: default_quota["id"])&.value
      override_quota_value || default_quota["#{reputation}_value"]
    end
  end

  def quota_available?(resource_type, requested_additional_usage)
    effective_quota_value(resource_type) >= current_resource_usage(resource_type) + requested_additional_usage
  end

  def validate
    super
    if new? || changed_columns.include?(:name)
      validates_format(%r{\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z}i, :name, message: "must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number")
    end
  end

  def default_private_subnet(location)
    name = "default-#{location.display_name[0, 55]}"
    location_id = location.id
    ps = private_subnets_dataset.first(location_id:, name:)
    ps || Prog::Vnet::SubnetNexus.assemble(id, name:, location_id:).subject
  end

  def visible_location_names
    (get_ff_visible_locations || []) | Location.where(id: DB[:vm_host].where(project_id: id).select(:location_id)).select_map(:name)
  end

  def dedicated_location_ids_dataset
    Location.where(dedicated: true, id: DB[:vm_host].where(project_id: id).select(:location_id)).select(:id)
  end

  def total_github_amount(begin_time, end_time)
    BillingRecord.total_amount_by_rate(project_id: id, billing_rate_id: Github::MINUTE_BILLING_RATE_IDS, begin_time:, end_time:)
      .sum { |billing_rate_id, total_amount| total_amount * BillingRate.from_id(billing_rate_id)["unit_price"] }
  end

  def self.feature_flag(*flags, into: self)
    flags.map!(&:to_s).each do |flag|
      into.module_eval do
        define_method :"set_ff_#{flag}" do |value|
          update(feature_flags: feature_flags.merge({flag => value}).slice(*flags))
        end

        define_method :"get_ff_#{flag}" do
          feature_flags[flag]
        end
      end
    end
  end

  feature_flag(
    :allocator_diagnostics,
    :authentication_audit_log,
    :aws_alien_runners_ratio,
    :aws_cloudwatch_logs,
    :early_jit_registration,
    :enable_aws_48xlarge,
    :enable_c3_standard_lssd,
    :enable_c3d_highmem_lssd,
    :enable_c3d_standard_lssd,
    :enable_c4_highmem_lssd,
    :enable_c4_standard_lssd,
    :enable_c4a_highmem_lssd,
    :enable_c4a_standard_lssd,
    :enable_c4d_highmem_lssd,
    :enable_c4d_standard_lssd,
    :enable_c6gd,
    :enable_c6id,
    :enable_c7gd,
    :enable_c8gd,
    :enable_c8id,
    :enable_i7i,
    :enable_i7ie,
    :enable_i8ge,
    :enable_m6id,
    :enable_m6gd,
    :enable_m7gd,
    :enable_m8id,
    :enable_n2d_highmem,
    :enable_n2d_standard,
    :enable_r6gd,
    :enable_r6id,
    :enable_r7gd,
    :enable_r8gd,
    :enable_r8id,
    :enable_z3_highmem_highlssd,
    :enable_z3_highmem_standardlssd,
    :enable_z4d_highmem_highlssd,
    :enable_z4d_highmem_standardlssd,
    :free_runner_upgrade_until,
    :gcp_alien_runners_ratio,
    :github_billing_by_repository,
    :github_runner_metrics,
    :gpu_vm,
    :hard_runner_concurrency_limit,
    :infiniband,
    :invoice_in_eur,
    :ipv6_disabled,
    :kvm_alien_runner_repositories,
    :no_alien_runner_repositories,
    :no_alien_runners,
    :postgres_backup_long_period,
    :postgres_backup_schedule,
    :postgres_enable_maintenance_window_days,
    :postgres_hostname_override,
    :postgres_init_script,
    :postgres_maintenance_window_platform_only,
    :private_locations,
    :require_mfa_or_omniauth,
    :skip_runner_pool,
    :spill_to_alien_runners,
    :visible_locations,
    :visible_postgres_locations,
    :vm_public_ssh_keys,
    :vnuma,
    :vpc_peering_aws,
    :vpc_peering_gcp,
    :postgres_aws_use_different_azs_for_standbys,
    :postgres_backup_download_minio,
    :postgres_backup_from_standby_default,
    :postgres_instance_type_fallback,
    :postgres_walg_optimized_config_disabled,
    :postgres_walg_direct_io_disabled,
    :cache_proxy_download_url,
    :postgres_aws_ssh_ipv6,
    :private_link_service_aws,
    :private_link_service_gcp,
    :postgres_gcp_dual_nic,
    :postgres_gcp_ssh_ipv6,
  )
end

# Table: project
# Columns:
#  id                        | uuid                     | PRIMARY KEY
#  name                      | text                     | NOT NULL
#  visible                   | boolean                  | NOT NULL DEFAULT true
#  billing_info_id           | uuid                     |
#  created_at                | timestamp with time zone | NOT NULL DEFAULT now()
#  feature_flags             | jsonb                    | NOT NULL DEFAULT '{}'::jsonb
#  billable                  | boolean                  | NOT NULL DEFAULT true
#  reputation                | text                     | NOT NULL DEFAULT 'new'::text
#  gcp_dedicated_subnet_vpcs | boolean                  | NOT NULL DEFAULT false
#  cutoff_at                 | timestamp with time zone |
# Indexes:
#  project_pkey                      | PRIMARY KEY btree (id)
#  project_right(id::text, 10)_index | UNIQUE btree ("right"(id::text, 10))
#  project_billing_info_id_index     | btree (billing_info_id)
# Check constraints:
#  reputation_check | (reputation = ANY (ARRAY['new'::text, 'verified'::text, 'limited'::text]))
# Foreign key constraints:
#  project_billing_info_id_fkey | (billing_info_id) REFERENCES billing_info(id)
# Referenced By:
#  access_control_entry      | access_control_entry_project_id_fkey      | (project_id) REFERENCES project(id)
#  access_tag                | access_tag_project_id_fkey                | (project_id) REFERENCES project(id)
#  account_default_project   | account_default_project_project_id_fkey   | (project_id) REFERENCES project(id) ON DELETE CASCADE
#  action_tag                | action_tag_project_id_fkey                | (project_id) REFERENCES project(id)
#  api_key                   | api_key_project_id_fkey                   | (project_id) REFERENCES project(id)
#  detachable_volume         | detachable_volume_project_id_fkey         | (project_id) REFERENCES project(id)
#  dns_zone                  | dns_zone_project_id_fkey                  | (project_id) REFERENCES project(id)
#  firewall                  | firewall_project_id_fkey                  | (project_id) REFERENCES project(id)
#  gcp_vpc                   | gcp_vpc_project_id_fkey                   | (project_id) REFERENCES project(id)
#  github_installation       | github_installation_project_id_fkey       | (project_id) REFERENCES project(id)
#  inference_endpoint        | inference_endpoint_project_id_fkey        | (project_id) REFERENCES project(id)
#  inference_router          | inference_router_project_id_fkey          | (project_id) REFERENCES project(id)
#  kubernetes_cluster        | kubernetes_cluster_project_id_fkey        | (project_id) REFERENCES project(id)
#  load_balancer             | load_balancer_project_id_fkey             | (project_id) REFERENCES project(id)
#  location                  | location_project_id_fkey                  | (project_id) REFERENCES project(id)
#  machine_image             | machine_image_project_id_fkey             | (project_id) REFERENCES project(id)
#  machine_image_store       | machine_image_store_project_id_fkey       | (project_id) REFERENCES project(id)
#  minio_cluster             | minio_cluster_project_id_fkey             | (project_id) REFERENCES project(id)
#  object_tag                | object_tag_project_id_fkey                | (project_id) REFERENCES project(id)
#  parseable_resource        | parseable_resource_project_id_fkey        | (project_id) REFERENCES project(id)
#  private_subnet            | private_subnet_project_id_fkey            | (project_id) REFERENCES project(id)
#  project_discount_code     | project_discount_code_project_id_fkey     | (project_id) REFERENCES project(id)
#  project_invitation        | project_invitation_project_id_fkey        | (project_id) REFERENCES project(id)
#  project_quota             | project_quota_project_id_fkey             | (project_id) REFERENCES project(id)
#  resource_credit           | resource_credit_project_id_fkey           | (project_id) REFERENCES project(id)
#  resource_discount         | resource_discount_project_id_fkey         | (project_id) REFERENCES project(id)
#  ssh_public_key            | ssh_public_key_project_id_fkey            | (project_id) REFERENCES project(id)
#  subject_tag               | subject_tag_project_id_fkey               | (project_id) REFERENCES project(id)
#  usage_alert               | usage_alert_project_id_fkey               | (project_id) REFERENCES project(id)
#  victoria_metrics_resource | victoria_metrics_resource_project_id_fkey | (project_id) REFERENCES project(id)
#  vm                        | vm_project_id_fkey                        | (project_id) REFERENCES project(id)
#  vm_host                   | vm_host_project_id_fkey                   | (project_id) REFERENCES project(id)

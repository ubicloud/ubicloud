# frozen_string_literal: true

require "aws-sdk-s3"

require_relative "../../model"

class GithubRepository < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :installation, class: :GithubInstallation
  one_to_many :runners, key: :repository_id, class: :GithubRunner, read_only: true
  one_to_many :cache_entries, key: :repository_id, class: :GithubCacheEntry, remover: nil, clearer: nil
  one_to_one :active_billing_record, class: :BillingRecord, key: :resource_id, read_only: true, &:active
  one_to_many :active_workflow_runs, key: :repository_id, class: :GithubActiveWorkflowRun, read_only: true, order: [Sequel.desc(:run_id), Sequel.desc(:run_attempt)]
  one_to_many :completed_workflow_runs, key: :repository_id, class: :GithubCompletedWorkflowRun, read_only: true, order: [Sequel.desc(:create_date), Sequel.desc(:run_id), Sequel.desc(:run_attempt)]
  one_to_many :completed_workflow_jobs, key: :repository_id, class: :GithubCompletedWorkflowJob, read_only: true, order: [Sequel.desc(:workflow_run_create_date), Sequel.desc(:job_id)]

  plugin :association_dependencies, cache_entries: :destroy

  plugin ResourceMethods, encrypted_columns: :secret_key
  plugin SemaphoreMethods, :destroy, :reset_blob_storage
  dataset_module Pagination

  TEMPORARY_CREDENTIALS = "temp-creds"
  NO_RUNNER_LAST_JOB_CUTOFF = Time.utc(2000)

  dataset_module do
    where :with_runners, Sequel[:last_job_at] > NO_RUNNER_LAST_JOB_CUTOFF
  end

  def self.cache_size_limit
    10_737_418_240 # 10GB
  end

  def bucket_name
    super || (Config.is_e2e ? "e2e-#{ubid}" : ubid)
  end

  def repository_name
    name.split("/", 2).last
  end

  def cache_storage_gib
    installation.cache_storage_gib + (extra_cache_storage_gib || 0)
  end

  def update_extra_cache_storage_gib(gib)
    DB.transaction do
      update(extra_cache_storage_gib: gib)

      project = installation.project
      if project.billable
        active_billing_record&.finalize
        if gib
          BillingRecord.create(
            project_id: project.id,
            resource_id: id,
            resource_name: name,
            billing_rate_id: BillingRate.from_resource_properties("GitHubCacheStorage", "standard", "global")["id"],
            amount: gib,
          )
        end
      end
    end
  end

  def self.cache_storage_step_gib
    25
  end

  def self.self_serve_extra_cache_storage_limit_gib
    500
  end

  def self.cache_storage_unit_price
    BillingRate.unit_price_from_resource_properties("GitHubCacheStorage", "standard", "global")
  end

  def self.cache_storage_monthly_price(gib)
    (gib * cache_storage_unit_price * InvoiceGenerator::MONTHLY_CAP_MINUTES).round(2)
  end

  def self.cache_storage_price_until_month_end(gib, now: Time.now)
    now = now.utc
    next_month = Date.new(now.year, now.month) >> 1
    minutes = [(Time.utc(next_month.year, next_month.month) - now) / 60, InvoiceGenerator::MONTHLY_CAP_MINUTES].min
    (gib * minutes * cache_storage_unit_price).round(2)
  end

  def self.cache_storage_prepayment_amount(gib, now: Time.now)
    [cache_storage_price_until_month_end(gib, now:), Config.minimum_invoice_charge_threshold].max
  end

  def prepayment_required?
    project = installation.project
    !!(project.billable && Config.stripe_secret_key)
  end

  def increase_cache_storage(extra_gib)
    added_gib = extra_gib - (extra_cache_storage_gib || 0)
    if prepayment_required?
      prepayment = Prepayment.charge(installation.project, amount: self.class.cache_storage_prepayment_amount(added_gib), name: "Prepaid cache storage for #{name}")
    end
    update_extra_cache_storage_gib(extra_gib)
    prepayment
  end

  def use_temporary_credentials?
    access_key == TEMPORARY_CREDENTIALS
  end

  def blob_storage_client
    @blob_storage_client ||= if use_temporary_credentials?
      temporary_credentials_client(scope: "object-read-write")
    else
      s3_client(access_key, secret_key)
    end
  end

  def url_presigner(action, key)
    client = if use_temporary_credentials?
      temporary_credentials_client(actions: [action], paths: {prefixPaths: [], objectPaths: [key]})
    else
      blob_storage_client
    end
    Aws::S3::Presigner.new(client:)
  end

  private def temporary_credentials_client(**claims)
    now = Time.now.to_i
    access_key_id = Config.github_cache_blob_storage_access_key
    payload = {
      sub: Config.github_cache_blob_storage_account_id,
      iss: access_key_id,
      aud: URI(Config.github_cache_blob_storage_endpoint).host,
      iat: now,
      exp: now + GithubCacheEntry.presigned_url_expires_in,
      bucket: bucket_name,
      **claims,
    }
    jwt = JWT.encode(payload, Config.github_cache_blob_storage_secret_key, "HS256", {typ: "JWT"})
    s3_client(access_key_id, Digest::SHA256.hexdigest(jwt), session_token: Base64.strict_encode64("jwt/#{jwt}"))
  end

  def self.admin_client
    s3_client(Config.github_cache_blob_storage_access_key, Config.github_cache_blob_storage_secret_key)
  end

  def admin_client
    @admin_client ||= self.class.admin_client
  end

  def destroy_blob_storage
    # Abort any ongoing multipart uploads to ensure the bucket is empty before deleting it
    # It might fail with Unauthorized error if the bucket or token is deleted already.
    begin
      blob_storage_client.list_multipart_uploads(bucket: bucket_name).uploads.each do
        blob_storage_client.abort_multipart_upload(bucket: bucket_name, key: it.key, upload_id: it.upload_id)
      end
    rescue Aws::S3::Errors::Unauthorized, Aws::S3::Errors::NoSuchBucket
      Clog.emit("Repository credentials failed to abort multipart uploads", {failed_abort_multipart_uploads: {bucket_name:}})
    end

    begin
      admin_client.delete_bucket(bucket: bucket_name)
    rescue Aws::S3::Errors::NoSuchBucket
      Clog.emit("Bucket already deleted", {failed_bucket_destroy: {bucket_name:}})
    end

    begin
      CloudflareClient.new(Config.github_cache_blob_storage_api_key).delete_token(access_key) unless use_temporary_credentials?
    rescue Excon::Error::HTTPStatus
      Clog.emit("Repository credentials failed to delete Cloudflare token", {failed_cloudflare_token_delete: {bucket_name:}})
    end

    this.update(bucket_name: nil, access_key: nil, secret_key: nil)
  end

  def switch_to_temporary_credentials
    return if !access_key || use_temporary_credentials?
    CloudflareClient.new(Config.github_cache_blob_storage_api_key).delete_token(access_key)
    this.where(access_key:).update(access_key: TEMPORARY_CREDENTIALS, secret_key: nil)
  end

  def self.create_bucket(bucket_name, rescue_bucket_already_owned: true, location: nil)
    admin_client.create_bucket({
      bucket: bucket_name,
      create_bucket_configuration: {location_constraint: location || Config.github_cache_blob_storage_region},
    })
  rescue Aws::S3::Errors::BucketAlreadyOwnedByYou
    raise unless rescue_bucket_already_owned
  end

  def setup_blob_storage
    DB.transaction do
      lock!(:no_key_update)
      return if access_key

      unless (location = installation.preferred_cache_location)
        ds = DB[:github_repository_bucket_pool]
        bucket = ds
          .where(id: ds
            .limit(1)
            .for_update
            .skip_locked
            .select(:id))
          .returning
          .delete
          .first
      end

      if bucket
        bucket = GithubRepositoryBucketPool.call(bucket)
        update(bucket_name: bucket.ubid, access_key: bucket.access_key, secret_key: bucket.secret_key)
        Prog::Github::MaintainRepositoryBucketPool.schedule_strand
      else
        new_bucket_name = location ? "#{bucket_name}-#{location}" : bucket_name
        self.class.create_bucket(new_bucket_name, location:)
        update(bucket_name: new_bucket_name, access_key: TEMPORARY_CREDENTIALS)
        Clog.emit("Blob storage setup completed", {blob_storage_setup_completed: {bucket_name:}})
      end
    end
  end

  def self.s3_client(access_key_id, secret_access_key, session_token: nil)
    Aws::S3::Client.new(
      endpoint: Config.github_cache_blob_storage_endpoint,
      access_key_id:,
      secret_access_key:,
      session_token:,
      region: Config.github_cache_blob_storage_region,
      request_checksum_calculation: "when_required",
      response_checksum_validation: "when_required",
      # We only issue small control-plane calls through this client (multipart
      # create/complete/abort, delete); blob data moves over presigned URLs
      # directly from the runner. Without explicit timeouts the AWS SDK defaults
      # (15s open / 60s read, 3 retries) let a hung R2 call exceed the 30s web
      # request timeout. Bound them so a slow R2 fails fast instead: the
      # network-hang worst case is (1 + retry_limit) * http_read_timeout = ~24s,
      # which stays under the 30s web request timeout.
      http_open_timeout: 5,
      http_read_timeout: 8,
      retry_limit: 2,
    )
  end

  def s3_client(access_key_id, secret_access_key, session_token: nil)
    self.class.s3_client(access_key_id, secret_access_key, session_token:)
  end
end

# Table: github_repository
# Columns:
#  id                      | uuid                     | PRIMARY KEY
#  installation_id         | uuid                     |
#  name                    | text                     | NOT NULL
#  created_at              | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  last_job_at             | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  last_check_at           | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  default_branch          | text                     |
#  access_key              | text                     |
#  secret_key              | text                     |
#  no_cache_since          | timestamp with time zone |
#  bucket_name             | text                     |
#  extra_cache_storage_gib | integer                  |
# Indexes:
#  github_repository_pkey                       | PRIMARY KEY btree (id)
#  github_repository_installation_id_name_index | UNIQUE btree (installation_id, name)
# Check constraints:
#  github_repository_extra_cache_storage_gib_positive | (extra_cache_storage_gib > 0)
# Foreign key constraints:
#  github_repository_installation_id_fkey | (installation_id) REFERENCES github_installation(id)
# Referenced By:
#  github_active_workflow_run | github_active_workflow_run_repository_id_fkey | (repository_id) REFERENCES github_repository(id)
#  github_cache_entry         | github_cache_entry_repository_id_fkey         | (repository_id) REFERENCES github_repository(id)
#  github_runner              | github_runner_repository_id_fkey              | (repository_id) REFERENCES github_repository(id)

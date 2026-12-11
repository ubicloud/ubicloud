# frozen_string_literal: true

require "stripe"
require_relative "../spec_helper"

RSpec.describe GithubRepository do
  subject(:github_repository) {
    project = Project.create(name: "test")
    installation = GithubInstallation.create(installation_id: 123, project_id: project.id, name: "test-user", type: "User")
    described_class.create(name: "test-owner/test", installation:, access_key: "my-token-id")
  }

  let(:blob_storage_client) { instance_double(Aws::S3::Client) }
  let(:cloudflare_client) { instance_double(CloudflareClient) }
  let(:now) { Time.now }
  let(:s3_client_options) { {request_checksum_calculation: "when_required", response_checksum_validation: "when_required", http_open_timeout: 5, http_read_timeout: 8, retry_limit: 2} }
  let(:expected_claims) {
    {"sub" => "123", "iss" => "parent-key", "aud" => "123.r2.cloudflarestorage.com", "iat" => now.to_i, "exp" => now.to_i + GithubCacheEntry.presigned_url_expires_in, "bucket" => github_repository.bucket_name}
  }

  before do
    allow(CloudflareClient).to receive(:new).and_return(cloudflare_client)
    allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
  end

  def expect_temporary_credentials
    github_repository.update(access_key: described_class::TEMPORARY_CREDENTIALS)
    expect(Time).to receive(:now).and_return(now).at_least(:once)
    expect(Config).to receive_messages(github_cache_blob_storage_endpoint: "https://123.r2.cloudflarestorage.com", github_cache_blob_storage_access_key: "parent-key", github_cache_blob_storage_secret_key: "parent-secret", github_cache_blob_storage_account_id: "123")
    client_args = {}
    expect(Aws::S3::Client).to receive(:new) do |**args|
      client_args.merge!(args)
      blob_storage_client
    end
    client_args
  end

  def temporary_credential_claims(client_args)
    session_token = client_args[:session_token]
    prefix, jwt = Base64.strict_decode64(session_token).split("/", 2)
    expect(prefix).to eq("jwt")
    expect(client_args).to eq(endpoint: "https://123.r2.cloudflarestorage.com", access_key_id: "parent-key", secret_access_key: Digest::SHA256.hexdigest(jwt), session_token:, region: Config.github_cache_blob_storage_region, **s3_client_options)
    claims, header = JWT.decode(jwt, "parent-secret", true, algorithm: "HS256")
    expect(header).to eq("alg" => "HS256", "typ" => "JWT")
    claims
  end

  describe ".with_runners" do
    it "excludes repositories that have not had runners" do
      github_repository
      no_runner_repository = described_class.create(name: "test-owner/no-runners", installation_id: github_repository.installation_id, last_job_at: described_class::NO_RUNNER_LAST_JOB_CUTOFF)
      expect(described_class.with_runners.all).to eq [github_repository]
      no_runner_repository.update(last_job_at: described_class::NO_RUNNER_LAST_JOB_CUTOFF + 1)
      expect(described_class.with_runners.order(:name).all).to eq [no_runner_repository, github_repository]
    end
  end

  describe "#blob_storage_client" do
    it "builds the S3 client with bounded timeouts and retries" do
      expect(Aws::S3::Client).to receive(:new).with(hash_including(
        http_open_timeout: 5,
        http_read_timeout: 8,
        retry_limit: 2,
      )).and_return(blob_storage_client)

      expect(github_repository.blob_storage_client).to eq(blob_storage_client)
    end

    it "builds the S3 client with temporary credentials for the bucket if the repository uses them" do
      client_args = expect_temporary_credentials
      expect(github_repository.blob_storage_client).to eq(blob_storage_client)
      expect(temporary_credential_claims(client_args)).to eq(expected_claims.merge("scope" => "object-read-write"))
    end
  end

  describe "#url_presigner" do
    let(:url_presigner) { instance_double(Aws::S3::Presigner) }

    it "presigns with the repository token" do
      expect(Aws::S3::Client).to receive(:new).with(endpoint: Config.github_cache_blob_storage_endpoint, access_key_id: "my-token-id", secret_access_key: nil, session_token: nil, region: Config.github_cache_blob_storage_region, **s3_client_options).and_return(blob_storage_client)
      expect(Aws::S3::Presigner).to receive(:new).with(client: blob_storage_client).and_return(url_presigner)
      expect(github_repository.url_presigner("GetObject", "cache/key")).to eq(url_presigner)
    end

    it "presigns with temporary credentials for one action on one object if the repository uses them" do
      client_args = expect_temporary_credentials
      expect(Aws::S3::Presigner).to receive(:new).with(client: blob_storage_client).and_return(url_presigner)
      expect(github_repository.url_presigner("GetObject", "cache/key")).to eq(url_presigner)
      expect(temporary_credential_claims(client_args)).to eq(expected_claims.merge("actions" => ["GetObject"], "paths" => {"prefixPaths" => [], "objectPaths" => ["cache/key"]}))
    end
  end

  describe "#cache_storage_gib" do
    it "returns the installation cache storage without extra storage" do
      expect(github_repository.cache_storage_gib).to eq(100)
    end

    it "adds the extra storage to the installation cache storage" do
      github_repository.update(extra_cache_storage_gib: 300)
      expect(github_repository.cache_storage_gib).to eq(400)
    end
  end

  describe "#update_extra_cache_storage_gib" do
    it "bills the extra storage" do
      github_repository.update_extra_cache_storage_gib(300)
      expect(github_repository.reload.extra_cache_storage_gib).to eq(300)
      record = github_repository.active_billing_record
      expect(record.project_id).to eq(github_repository.installation.project_id)
      expect(record.resource_name).to eq("test-owner/test")
      expect(record.billing_rate_id).to eq(BillingRate.from_resource_properties("GitHubCacheStorage", "standard", "global")["id"])
      expect(record.amount).to eq(300)
      expect(record.span.unbounded_end?).to be(true)
    end

    it "finalizes the previous billing record and opens a new one" do
      other_repository = described_class.create(name: "test-owner/other", installation: github_repository.installation)
      other_repository.update_extra_cache_storage_gib(50)
      github_repository.update_extra_cache_storage_gib(300)
      previous = github_repository.reload.active_billing_record
      previous.update(span: Sequel.pg_range((Time.now - 60 * 60)..nil))
      github_repository.reload.update_extra_cache_storage_gib(400)
      expect(previous.reload.span.unbounded_end?).to be(false)
      expect(github_repository.reload.active_billing_record.amount).to eq(400)
      expect(other_repository.reload.active_billing_record.span.unbounded_end?).to be(true)
    end

    it "finalizes the billing record when the extra storage is removed" do
      github_repository.update_extra_cache_storage_gib(300)
      record = github_repository.reload.active_billing_record
      record.update(span: Sequel.pg_range((Time.now - 60 * 60)..nil))
      github_repository.reload.update_extra_cache_storage_gib(nil)
      expect(github_repository.reload.extra_cache_storage_gib).to be_nil
      expect(record.reload.span.unbounded_end?).to be(false)
      expect(github_repository.active_billing_record).to be_nil
    end

    it "does not bill a non-billable project" do
      github_repository.installation.project.update(billable: false)
      github_repository.update_extra_cache_storage_gib(300)
      expect(github_repository.reload.extra_cache_storage_gib).to eq(300)
      expect(github_repository.active_billing_record).to be_nil
    end
  end

  describe "cache storage increase" do
    let(:project) { github_repository.installation.project }

    it "prices extra storage per month" do
      expect(described_class.cache_storage_monthly_price(25)).to eq(1.0)
    end

    it "prices extra storage until the end of the month" do
      expect(described_class.cache_storage_price_until_month_end(25, now: Time.utc(2026, 12, 11, 12))).to eq(0.73)
      expect(described_class.cache_storage_price_until_month_end(50, now: Time.utc(2026, 12, 1))).to eq(2.0)
      expect(described_class.cache_storage_price_until_month_end(25, now: Time.utc(2026, 12, 25))).to eq(0.25)
    end

    it "charges at least the minimum for the prepayment" do
      expect(described_class.cache_storage_prepayment_amount(25, now: Time.utc(2026, 12, 11, 12))).to eq(0.73)
      expect(described_class.cache_storage_prepayment_amount(25, now: Time.utc(2026, 12, 25))).to eq(0.5)
    end

    it "increases the limit without a charge if billing is not enabled" do
      github_repository.update(extra_cache_storage_gib: 30)
      expect(github_repository.prepayment_required?).to be false
      expect(github_repository.increase_cache_storage(55)).to be_nil
      expect(github_repository.reload.extra_cache_storage_gib).to eq(55)
      expect(Prepayment.count).to eq(0)
    end

    it "increases the limit without a charge if the project is not billable" do
      project.update(billable: false)
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
      expect(github_repository.prepayment_required?).to be false
    end

    it "charges the prepayment and increases the limit" do
      project.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)
      PaymentMethod.create(billing_info_id: project.billing_info_id, stripe_id: "pm_1")
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
      payment_intents_service = instance_double(Stripe::PaymentIntentService)
      allow(StripeClient).to receive(:payment_intents).and_return(payment_intents_service)
      amount = described_class.cache_storage_prepayment_amount(50)
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: (amount * 100).round, currency: "usd", description: "Prepaid cache storage for test-owner/test"))
        .and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890"))
      # rubocop:enable RSpec/VerifiedDoubles

      expect(github_repository.prepayment_required?).to be true
      prepayment = github_repository.increase_cache_storage(50)
      expect(github_repository.reload.extra_cache_storage_gib).to eq(50)
      expect(github_repository.active_billing_record.amount).to eq(50)
      expect(prepayment).to eq(Prepayment.first)
      expect(prepayment.project_id).to eq(project.id)
      expect(prepayment.amount).to eq(amount)
    end
  end

  describe ".destroy_blob_storage" do
    let(:uploads) { instance_double(Aws::S3::Types::ListMultipartUploadsOutput, uploads: [instance_double(Aws::S3::Types::MultipartUpload, key: "test-key", upload_id: "test-upload-id")]) }

    it "deletes the bucket and token" do
      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(uploads)
      expect(blob_storage_client).to receive(:abort_multipart_upload).with(bucket: github_repository.bucket_name, key: "test-key", upload_id: "test-upload-id")
      expect(blob_storage_client).to receive(:delete_bucket).with(bucket: github_repository.bucket_name)
      expect(cloudflare_client).to receive(:delete_token).with(github_repository.access_key)
      github_repository.destroy_blob_storage
      expect(github_repository.reload.access_key).to be_nil
    end

    it "succeeds if the bucket is already deleted" do
      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(instance_double(Aws::S3::Types::ListMultipartUploadsOutput, uploads: []))
      expect(blob_storage_client).to receive(:delete_bucket).and_raise(Aws::S3::Errors::NoSuchBucket.new(nil, nil))
      expect(cloudflare_client).to receive(:delete_token).with(github_repository.access_key)
      github_repository.destroy_blob_storage
      expect(github_repository.reload.access_key).to be_nil
    end

    it "succeed if can not abort multipart uploads" do
      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(uploads)
      expect(blob_storage_client).to receive(:abort_multipart_upload).with(bucket: github_repository.bucket_name, key: "test-key", upload_id: "test-upload-id").and_raise(Aws::S3::Errors::Unauthorized.new(nil, nil))
      expect(blob_storage_client).to receive(:delete_bucket).with(bucket: github_repository.bucket_name)
      expect(cloudflare_client).to receive(:delete_token).with(github_repository.access_key)
      github_repository.destroy_blob_storage
      expect(github_repository.reload.access_key).to be_nil
    end

    it "clears the credentials even if it can not delete the token" do
      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(uploads)
      expect(blob_storage_client).to receive(:abort_multipart_upload).with(bucket: github_repository.bucket_name, key: "test-key", upload_id: "test-upload-id")
      expect(blob_storage_client).to receive(:delete_bucket).with(bucket: github_repository.bucket_name)
      expect(cloudflare_client).to receive(:delete_token).with(github_repository.access_key).and_raise(Excon::Error::HTTPStatus.new("Expected(200) <=> Actual(520 Unknown)", nil, Excon::Response.new(body: "foo")))
      github_repository.destroy_blob_storage
      expect(github_repository.reload.access_key).to be_nil
    end

    it "deletes only the bucket if the repository uses temporary credentials" do
      github_repository.update(access_key: described_class::TEMPORARY_CREDENTIALS)
      expect(Config).to receive_messages(github_cache_blob_storage_endpoint: "https://123.r2.cloudflarestorage.com", github_cache_blob_storage_secret_key: "parent-secret")
      expect(blob_storage_client).to receive(:list_multipart_uploads).with(bucket: github_repository.bucket_name).and_return(instance_double(Aws::S3::Types::ListMultipartUploadsOutput, uploads: []))
      expect(blob_storage_client).to receive(:delete_bucket).with(bucket: github_repository.bucket_name)
      expect(cloudflare_client).not_to receive(:delete_token)
      github_repository.destroy_blob_storage
      expect(github_repository.reload.access_key).to be_nil
    end
  end

  describe "#switch_to_temporary_credentials" do
    it "deletes the token and marks the repository as using temporary credentials" do
      github_repository.update(secret_key: "my-token-secret")
      expect(cloudflare_client).to receive(:delete_token).with("my-token-id")
      github_repository.switch_to_temporary_credentials
      github_repository.reload
      expect(github_repository.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
      expect(github_repository.secret_key).to be_nil
    end

    it "leaves the repository alone if its blob storage is destroyed while deleting the token" do
      expect(cloudflare_client).to receive(:delete_token).with("my-token-id") do
        github_repository.this.update(access_key: nil)
      end
      github_repository.switch_to_temporary_credentials
      expect(github_repository.reload.access_key).to be_nil
    end

    it "does nothing for a repository without blob storage" do
      github_repository.update(access_key: nil)
      expect(cloudflare_client).not_to receive(:delete_token)
      github_repository.switch_to_temporary_credentials
      expect(github_repository.reload.access_key).to be_nil
    end

    it "does nothing for a repository already using temporary credentials" do
      github_repository.update(access_key: described_class::TEMPORARY_CREDENTIALS)
      expect(cloudflare_client).not_to receive(:delete_token)
      github_repository.switch_to_temporary_credentials
      expect(github_repository.reload.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
    end
  end

  describe ".setup_blob_storage" do
    before { github_repository.update(access_key: nil, secret_key: nil) }

    it "creates a bucket that uses temporary credentials" do
      bucket_name = github_repository.bucket_name
      expect(Config).to receive_messages(github_cache_blob_storage_region: "weur")
      expect(blob_storage_client).to receive(:create_bucket).with({bucket: bucket_name, create_bucket_configuration: {location_constraint: "weur"}})
      expect(CloudflareClient).not_to receive(:new)
      expect(Clog).to receive(:emit).with("Blob storage setup completed", instance_of(Hash)).and_return({blob_storage_setup_completed: {bucket_name:}})
      github_repository.setup_blob_storage
      expect(github_repository.reload.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
      expect(github_repository.secret_key).to be_nil
    end

    it "uses a precreated bucket if one is available" do
      bucket = GithubRepositoryBucketPool.create(access_key: "precreated-key", secret_key: Digest::SHA256.hexdigest("precreated-secret"))
      other_bucket = GithubRepositoryBucketPool.create(access_key: "other-key", secret_key: "other-secret")
      st = Strand.create(id: Prog::Github::MaintainRepositoryBucketPool::STRAND_ID, prog: "Github::MaintainRepositoryBuckets", label: "wait", schedule: Time.now + 60 * 60)
      expect(blob_storage_client).not_to receive(:create_bucket)

      expect { github_repository.setup_blob_storage }.to change(GithubRepositoryBucketPool, :count).from(2).to(1)
      remaining_bucket = GithubRepositoryBucketPool.first
      used_bucket = (remaining_bucket.id == bucket.id) ? other_bucket : bucket
      github_repository.reload
      expect(github_repository.bucket_name).to eq(used_bucket.ubid)
      expect(github_repository.access_key).to eq(used_bucket.access_key)
      expect(github_repository.secret_key).to eq(used_bucket.secret_key)
      expect(st.reload.schedule).to be_within(5).of(Time.now)
    end

    it "creates a bucket named after the installation's preferred cache location instead of using a precreated bucket" do
      github_repository.installation.update(allocator_preferences: {"location_filter" => [Location::LEASEWEB_WDC02_ID]})
      GithubRepositoryBucketPool.create(access_key: "precreated-key", secret_key: Digest::SHA256.hexdigest("precreated-secret"))
      bucket_name = "#{github_repository.ubid}-enam"
      expect(blob_storage_client).to receive(:create_bucket).with({bucket: bucket_name, create_bucket_configuration: {location_constraint: "enam"}})
      github_repository.setup_blob_storage
      github_repository.reload
      expect(github_repository.bucket_name).to eq(bucket_name)
      expect(github_repository.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
      expect(github_repository.secret_key).to be_nil
      expect(GithubRepositoryBucketPool.count).to eq(1)
    end

    it "prefixes the bucket name with e2e in e2e runs" do
      allow(Config).to receive(:is_e2e).and_return(true)
      expect(blob_storage_client).to receive(:create_bucket).with(hash_including(bucket: "e2e-#{github_repository.ubid}"))
      github_repository.setup_blob_storage
      expect(github_repository.reload.bucket_name).to eq("e2e-#{github_repository.ubid}")
    end

    it "succeeds if the bucket already exists and access key does not exist" do
      expect(Config).to receive_messages(github_cache_blob_storage_region: "weur")
      expect(blob_storage_client).to receive(:create_bucket).and_raise(Aws::S3::Errors::BucketAlreadyOwnedByYou.new(nil, nil))
      github_repository.setup_blob_storage
      expect(github_repository.reload.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
    end

    it "does nothing if the repository already uses temporary credentials" do
      github_repository.update(access_key: described_class::TEMPORARY_CREDENTIALS)
      GithubRepositoryBucketPool.create(access_key: described_class::TEMPORARY_CREDENTIALS, secret_key: described_class::TEMPORARY_CREDENTIALS)
      github_repository.setup_blob_storage
      expect(github_repository.reload.access_key).to eq(described_class::TEMPORARY_CREDENTIALS)
      expect(GithubRepositoryBucketPool.count).to eq(1)
    end

    it "does nothing if the repository already has a token" do
      github_repository.update(access_key: "existing-key", secret_key: Digest::SHA256.hexdigest("existing-secret"))
      github_repository.setup_blob_storage
      expect(github_repository.reload.access_key).to eq("existing-key")
    end
  end
end

# frozen_string_literal: true

require_relative "../../model/spec_helper"
require "octokit"

RSpec.describe Prog::Github::GithubRepositoryNexus do
  subject(:nx) {
    st = Strand.create_with_id(repository, prog: "Github::GithubRepositoryNexus", label: "wait")
    described_class.new(st)
  }

  let(:project) { Project.create(name: "test") }
  let(:installation) { GithubInstallation.create(installation_id: 123, project_id: project.id, name: "test-user", type: "User") }
  let(:repository) {
    GithubRepository.create(name: "ubicloud/ubicloud", last_job_at: Time.now, installation_id: installation.id)
  }

  let(:now) { Time.now.round }
  let(:client) { instance_double(Octokit::Client) }

  before do
    allow(Github).to receive(:installation_client).and_return(client)
    allow(client).to receive(:auto_paginate=)
    allow(Time).to receive(:now).and_return(now)
  end

  describe ".assemble" do
    it "creates github repository or updates last_job_at if the repository exists" do
      expect {
        described_class.assemble(installation, "ubicloud/ubicloud", "master")
      }.to change(GithubRepository, :count).from(0).to(1)
      repository = described_class.assemble(installation, "ubicloud/ubicloud", "main").subject
      expect(GithubRepository.count).to eq(1)
      expect(Strand.where(prog: "Github::GithubRepositoryNexus").count).to eq(1)
      expect(repository.last_job_at).to eq(now)
      expect(repository.default_branch).to eq("main")
      described_class.assemble(installation, "ubicloud/ubicloud", nil)
      expect(repository.reload.default_branch).to eq("main")
    end

    it "backdates last_job_at for a new repository if update_last_job_at is false" do
      repository = described_class.assemble(installation, "ubicloud/ubicloud", nil, update_last_job_at: false).subject
      expect(repository.last_job_at).to eq(now - described_class::BACKDATE_LAST_JOB_AT)
      expect(repository.last_job_at).to be < GithubRepository::NO_RUNNER_LAST_JOB_CUTOFF
      expect(repository.default_branch).to be_nil
      expect(GithubRepository.with_runners.all).to eq []
      expect(Strand[repository.id].label).to eq("wait")
    end

    it "does not update last_job_at of an existing repository if update_last_job_at is false" do
      repository = GithubRepository.create(installation_id: installation.id, name: "ubicloud/ubicloud", last_job_at: now - 60)
      described_class.assemble(installation, "ubicloud/ubicloud", "main", update_last_job_at: false)
      expect(GithubRepository.count).to eq(1)
      expect(repository.reload.last_job_at).to eq(now - 60)
      expect(repository.default_branch).to eq("main")
    end

    it "does not reschedule the strand of an existing repository with runners" do
      repository = GithubRepository.create(installation_id: installation.id, name: "ubicloud/ubicloud", last_job_at: now - 60)
      strand = Strand.create_with_id(repository, prog: "Github::GithubRepositoryNexus", label: "wait", schedule: now + 5 * 60)
      described_class.assemble(installation, "ubicloud/ubicloud", "main")
      expect(repository.reload.last_job_at).to eq(now)
      expect(strand.reload.schedule).to eq(now + 5 * 60)
    end

    it "sets last_job_at and wakes the strand of a repository that has not had runners" do
      repository = described_class.assemble(installation, "ubicloud/ubicloud", "main", update_last_job_at: false).subject
      strand = Strand[repository.id]
      strand.update(schedule: now + 60 * 60 * 24 * 365 * 1000)

      expect(described_class.assemble(installation, "ubicloud/ubicloud", "main").id).to eq(repository.id)
      expect(repository.reload.last_job_at).to eq(now + 60)
      expect(GithubRepository.with_runners.all).to eq [repository]
      expect(strand.reload.schedule).to be_within(5).of(now)
      expect(Strand.where(prog: "Github::GithubRepositoryNexus").count).to eq(1)

      described_class.assemble(installation, "ubicloud/ubicloud", "main")
      expect(repository.reload.last_job_at).to eq(now)
    end
  end

  describe ".repository_id" do
    let(:far_future) { now + 60 * 60 * 24 * 365 * 1000 }

    def create_repository(last_job_at:, default_branch: "main", schedule: far_future)
      repository = GithubRepository.create(installation_id: installation.id, name: "ubicloud/ubicloud", last_job_at:, default_branch:)
      strand = Strand.create_with_id(repository, prog: "Github::GithubRepositoryNexus", label: "wait", schedule:)
      [repository, strand]
    end

    it "creates the repository and strand if the repository does not exist" do
      id = described_class.repository_id(installation, "ubicloud/ubicloud", "main")
      repository = GithubRepository[id]
      expect(repository.name).to eq("ubicloud/ubicloud")
      expect(repository.default_branch).to eq("main")
      expect(repository.last_job_at).to eq(now)
      expect(Strand[id].label).to eq("wait")
    end

    it "creates a backdated repository if the repository does not exist and update_last_job_at is false" do
      id = described_class.repository_id(installation, "ubicloud/ubicloud", nil, update_last_job_at: false)
      repository = GithubRepository[id]
      expect(repository.last_job_at).to be < GithubRepository::NO_RUNNER_LAST_JOB_CUTOFF
      expect(repository.default_branch).to be_nil
      expect(Strand[id].label).to eq("wait")
    end

    it "does not update the repository or strand if last_job_at is recent and default branch is unchanged" do
      repository, strand = create_repository(last_job_at: now - 60)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", "main")).to eq(repository.id)
      expect(repository.reload.last_job_at).to eq(now - 60)
      expect(repository.default_branch).to eq("main")
      expect(strand.reload.schedule).to eq(far_future)
    end

    it "does not update the repository or strand if last_job_at is recent and default branch is nil" do
      repository, strand = create_repository(last_job_at: now - 60)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", nil)).to eq(repository.id)
      expect(repository.reload.last_job_at).to eq(now - 60)
      expect(repository.default_branch).to eq("main")
      expect(strand.reload.schedule).to eq(far_future)
    end

    it "updates last_job_at and schedules the strand if last_job_at is not recent" do
      repository, strand = create_repository(last_job_at: now - 2 * 60 * 60)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", nil)).to eq(repository.id)
      expect(repository.reload.last_job_at).to be_within(60).of(Time.now)
      expect(repository.default_branch).to eq("main")
      expect(strand.reload.schedule).to be < far_future
    end

    it "updates last_job_at and wakes the strand of a repository that has not had runners" do
      repository, strand = create_repository(last_job_at: now - described_class::BACKDATE_LAST_JOB_AT, default_branch: nil)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", "main")).to eq(repository.id)
      expect(repository.reload.last_job_at).to be_within(60).of(Time.now)
      expect(repository.default_branch).to eq("main")
      expect(GithubRepository.with_runners.all).to eq [repository]
      expect(strand.reload.schedule).to be < far_future
    end

    it "updates default branch and last_job_at and schedules the strand if default branch changed" do
      repository, strand = create_repository(last_job_at: now - 60)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", "develop")).to eq(repository.id)
      expect(repository.reload.default_branch).to eq("develop")
      expect(repository.last_job_at).not_to eq(now - 60)
      expect(repository.last_job_at).to be_within(60).of(Time.now)
      expect(strand.reload.schedule).to be < far_future
    end

    it "does not update the repository or strand of an existing repository if update_last_job_at is false" do
      last_job_at = now - 2 * 60 * 60
      repository, strand = create_repository(last_job_at:)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", "main", update_last_job_at: false)).to eq(repository.id)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", nil, update_last_job_at: false)).to eq(repository.id)
      expect(described_class.repository_id(installation, "ubicloud/ubicloud", "develop", update_last_job_at: false)).to eq(repository.id)
      expect(repository.reload.last_job_at).to eq(last_job_at)
      expect(repository.default_branch).to eq("main")
      expect(strand.reload.schedule).to eq(far_future)
    end
  end

  describe ".check_queued_jobs" do
    it "creates extra runner if needed" do
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-1", alias_for: "ubicloud-standard-4")
      GithubCustomLabel.create(installation_id: installation.id, name: "custom-label-2", alias_for: "ubicloud-standard-8")

      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [
        {id: 1, run_attempt: 2, status: "queued", created_at: now},
        {id: 2, run_attempt: 1, status: "queued", created_at: now},
      ]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 2).and_return({jobs: [
        {status: "queued", labels: ["ubuntu-latest"]},
        {status: "queued", labels: ["ubicloud"]},
        {status: "queued", labels: ["ubicloud"]},
        {status: "queued", labels: ["ubicloud-standard-4"]},
        {status: "queued", labels: ["ubicloud-standard-8"]},
        {status: "queued", labels: ["custom-label-1"]},
        {status: "queued", labels: ["custom-label-2"]},
        {status: "failed", labels: ["ubicloud"]},
      ]})
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 2, 1).and_return({jobs: [
        {status: "queued", labels: ["ubicloud"]},
      ]})

      # Create existing runners (idle, no workflow_job) - these reduce the number of new runners needed
      [["ubicloud"], ["ubicloud-standard-8"], ["ubicloud-standard-4", "custom-label-1"]].each do |label, actual_label|
        GithubRunner.create(installation_id: installation.id, repository_id: repository.id, repository_name: "ubicloud/ubicloud", label:, actual_label: actual_label || label)
      end

      expect { expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60) }
        .to change(GithubRunner, :count).from(3).to(7)
        .and change { GithubRunner.where(label: "ubicloud").count }.from(1).to(3)
        .and change { GithubRunner.where(label: "ubicloud-standard-4").count }.from(1).to(2)
        .and change { GithubRunner.where(label: "ubicloud-standard-8").count }.from(1).to(2)
      expect(Strand.where(prog: "Github::GithubRunnerNexus").select_order_map(:schedule)).to eq([now, now + 1, now + 2, now + 3])
      expect(nx.polling_interval).to eq(5 * 60)
    end

    it "spreads the start of many runners over the start window" do
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [{id: 1, run_attempt: 1, status: "queued", created_at: now}]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: Array.new(120) { {status: "queued", labels: ["ubicloud"]} }})

      expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60)
        .and change(GithubRunner, :count).from(0).to(120)
      schedules = Strand.where(prog: "Github::GithubRunnerNexus").select_order_map(:schedule)
      expect(schedules.first).to eq(now)
      expect(schedules.last).to eq(now + 59.5)
    end

    it "uses the repository id for created runners and updates last_job_at without looking up the repository" do
      repository.update(last_job_at: now - 2 * 60 * 60)
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [{id: 1, run_attempt: 1, status: "queued", created_at: now}]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: Array.new(2) { {status: "queued", labels: ["ubicloud"]} }})
      expect(described_class).not_to receive(:repository_id)

      expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60)
        .and change(GithubRunner, :count).from(0).to(2)
      expect(GithubRunner.select_map(:repository_id)).to eq([repository.id, repository.id])
      expect(repository.reload.last_job_at).to be_within(60).of(now)
    end

    it "does not update last_job_at if no runners are needed" do
      last_job_at = now - 2 * 60 * 60
      repository.update(last_job_at:)
      GithubRunner.create(installation_id: installation.id, repository_id: repository.id, repository_name: "ubicloud/ubicloud", label: "ubicloud", actual_label: "ubicloud")
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [{id: 1, run_attempt: 1, status: "queued", created_at: now}]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: [{status: "queued", labels: ["ubicloud"]}]})

      expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60)
        .and not_change(GithubRunner, :count)
      expect(repository.reload.last_job_at).to eq(last_job_at)
    end

    it "stops checking runs if runtime is too long, creating runners for runs already checked" do
      expect(nx).to receive(:clock_time).and_return(0, 0, 61)
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [
        {id: 1, run_attempt: 1, status: "queued", created_at: now},
        {id: 2, run_attempt: 1, status: "queued", created_at: now},
      ]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: [
        {status: "queued", labels: ["ubicloud"]},
      ]})
      expect(client).not_to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 2, 1)

      expect { expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60) }.to change(GithubRunner, :count).from(0).to(1)
    end

    it "bases the deadline on the thread's apoptosis_at if set" do
      Thread.current[:apoptosis_at] = 100
      expect(nx).to receive(:clock_time).and_return(69, 71)
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: [
        {id: 1, run_attempt: 1, status: "queued", created_at: now},
        {id: 2, run_attempt: 1, status: "queued", created_at: now},
      ]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: [
        {status: "queued", labels: ["ubicloud"]},
      ]})
      expect(client).not_to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 2, 1)

      expect { expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60) }.to change(GithubRunner, :count).from(0).to(1)
    ensure
      Thread.current[:apoptosis_at] = nil
    end

    it "asks GitHub only for runs created in the last 7 days" do
      created_after = (now - 7 * 24 * 60 * 60).utc.strftime("%Y-%m-%d")
      expect(client).to receive(:repository_workflow_runs).with("ubicloud/ubicloud", {status: "queued", created: ">=#{created_after}"}).and_return({workflow_runs: [
        {id: 1, run_attempt: 1, status: "queued", created_at: now - 6 * 24 * 60 * 60},
        {id: 2, run_attempt: 1, status: "queued", created_at: now},
      ]})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 100, limit: 100)).at_least(:once)
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 1, 1).and_return({jobs: []})
      expect(client).to receive(:workflow_run_attempt_jobs).with("ubicloud/ubicloud", 2, 1).and_return({jobs: [
        {status: "queued", labels: ["ubicloud"]},
      ]})
      expect(Clog).to receive(:emit).with("polled queued runs", {polled_queued_runs: {repository_name: "ubicloud/ubicloud", count: 2, oldest_run_at: now - 6 * 24 * 60 * 60}}).and_call_original
      expect(Clog).to receive(:emit).with("extra runner needed", {needed_extra_runner: {repository_name: "ubicloud/ubicloud", label: "ubicloud", actual_label: "ubicloud", count: 1}}).and_call_original

      expect { expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(5 * 60) }.to change(GithubRunner, :count).from(0).to(1)
    end

    it "naps until the resets_at if remaining quota is low" do
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: []})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 8, limit: 100, resets_at: now + 8 * 60)).at_least(:once)
      expect(nx.check_queued_jobs(nap_seconds: nil)).to be_nil
      expect(nx.polling_interval).to eq(8 * 60)
    end

    it "increases polling interval if remaining quota is lower than 0.5" do
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: []})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 40, limit: 100)).at_least(:once)
      expect { nx.check_queued_jobs(nap_seconds: nil) }.to nap(15 * 60)
    end

    it "naps for the given number of seconds if provided" do
      expect(client).to receive(:repository_workflow_runs).and_return({workflow_runs: []})
      expect(client).to receive(:rate_limit).and_return(instance_double(Octokit::RateLimit, remaining: 40, limit: 100)).at_least(:once)
      expect { nx.check_queued_jobs(nap_seconds: 0) }.to nap(0)
    end

    it "does not poll jobs if the project has hit spending cutoff" do
      project.update(cutoff_at: Time.now)
      expect(client).not_to receive(:repository_workflow_runs)
      expect {
        expect(nx.check_queued_jobs(nap_seconds: nil)).to be_nil
      }.not_to change(GithubRunner, :count)
      expect(nx.polling_interval).to eq(5 * 60)
    end

    it "does not poll jobs if the project is not active" do
      project.update(visible: false)
      expect(nx.check_queued_jobs(nap_seconds: nil)).to be_nil
      expect(nx.polling_interval).to eq(24 * 60 * 60)
    end
  end

  describe ".cleanup_cache" do
    let(:blob_storage_client) { instance_double(Aws::S3::Client) }
    let(:bucket) { repository.bucket_name }
    let(:runner) { GithubRunner.create(installation_id: installation.id, repository_id: repository.id, repository_name: repository.name, label: "ubicloud") }

    before do
      allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
    end

    def create_cache_entry(**args)
      defaults = {key: "k#{Random.rand}", version: "v1", scope: "main", upload_id: "u#{Random.rand}", repository_id: repository.id, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b", committed_at: Time.now}
      GithubCacheEntry.create(defaults.merge!(args))
    end

    it "deletes cache entries that not accessed in the last 7 days" do
      cache_entry = create_cache_entry(last_accessed_at: now - 6 * 24 * 60 * 60)
      ten_days_old = create_cache_entry(last_accessed_at: now - 10 * 24 * 60 * 60)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: ten_days_old.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(cache_entry).to exist
      expect(ten_days_old).not_to exist
    end

    it "deletes cache entries created 90 minutes ago but not committed yet" do
      cache_entry = create_cache_entry(created_at: now - 80 * 60, committed_at: nil, created_by: runner.id)
      hundred_minutes_old = create_cache_entry(created_at: now - 100 * 60, committed_at: nil, created_by: runner.id)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: hundred_minutes_old.blob_key)
      expect(blob_storage_client).to receive(:abort_multipart_upload).with(bucket:, key: hundred_minutes_old.blob_key, upload_id: hundred_minutes_old.upload_id)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(cache_entry).to exist
      expect(hundred_minutes_old).not_to exist
    end

    it "deletes uncommitted cache entries whose runner is gone" do
      gone_runner_id = GithubRunner.generate_uuid
      cache_entry = create_cache_entry(committed_at: nil, created_by: runner.id)
      committed_entry = create_cache_entry(created_by: gone_runner_id)
      runner_gone = create_cache_entry(committed_at: nil, created_by: gone_runner_id)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: runner_gone.blob_key)
      expect(blob_storage_client).to receive(:abort_multipart_upload).with(bucket:, key: runner_gone.blob_key, upload_id: runner_gone.upload_id)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(cache_entry).to exist
      expect(committed_entry).to exist
      expect(runner_gone).not_to exist
    end

    it "deletes cache entries that older than 7 days not accessed yet" do
      six_days_old = create_cache_entry(last_accessed_at: nil, created_at: now - 6 * 24 * 60 * 60)
      ten_days_old = create_cache_entry(last_accessed_at: nil, created_at: now - 10 * 24 * 60 * 60)
      expect(blob_storage_client).not_to receive(:delete_object).with(bucket:, key: six_days_old.blob_key)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: ten_days_old.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(six_days_old).to exist
      expect(ten_days_old).not_to exist
    end

    it "deletes oldest cache entries if the total usage exceeds the default limit" do
      ninety_nine_gib_cache = create_cache_entry(created_at: now - 10 * 60, size: 99 * 1024 * 1024 * 1024)
      two_gib_cache = create_cache_entry(created_at: now - 11 * 60, size: 2 * 1024 * 1024 * 1024)
      three_gib_cache = create_cache_entry(created_at: now - 12 * 60, size: 3 * 1024 * 1024 * 1024)
      expect(blob_storage_client).not_to receive(:delete_object).with(bucket:, key: ninety_nine_gib_cache.blob_key)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: two_gib_cache.blob_key)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: three_gib_cache.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
    end

    it "deletes least recently used cache entries first if the total usage exceeds the limit" do
      ninety_eight_gib_cache = create_cache_entry(created_at: now - 10 * 60, size: 98 * 1024 * 1024 * 1024)
      recently_read_cache = create_cache_entry(created_at: now - 12 * 60, last_accessed_at: now - 60, size: 2 * 1024 * 1024 * 1024)
      unread_cache = create_cache_entry(created_at: now - 11 * 60, size: 3 * 1024 * 1024 * 1024)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: unread_cache.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(ninety_eight_gib_cache).to exist
      expect(recently_read_cache).to exist
      expect(unread_cache).not_to exist
    end

    it "excludes uncommitted cache entries" do
      hundred_two_gib_cache = create_cache_entry(created_at: now - 10 * 60, size: 102 * 1024 * 1024 * 1024)
      create_cache_entry(created_at: now - 13 * 60, size: nil)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: hundred_two_gib_cache.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
    end

    it "deletes oldest cache entries if the total usage exceeds the custom limit" do
      repository.installation.update(allocator_preferences: {})
      repository.installation.project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerCacheStorage"]["id"], value: 20)
      nineteen_gib_cache = create_cache_entry(created_at: now - 10 * 60, size: 19 * 1024 * 1024 * 1024)
      two_gib_cache = create_cache_entry(created_at: now - 11 * 60, size: 2 * 1024 * 1024 * 1024)
      three_gib_cache = create_cache_entry(created_at: now - 12 * 60, size: 3 * 1024 * 1024 * 1024)
      expect(blob_storage_client).not_to receive(:delete_object).with(bucket:, key: nineteen_gib_cache.blob_key)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: two_gib_cache.blob_key)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: three_gib_cache.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
    end

    it "deletes oldest cache entries if the total usage exceeds the limit with extra storage" do
      repository.update(extra_cache_storage_gib: 20)
      hundred_nineteen_gib_cache = create_cache_entry(created_at: now - 10 * 60, size: 119 * 1024 * 1024 * 1024)
      two_gib_cache = create_cache_entry(created_at: now - 11 * 60, size: 2 * 1024 * 1024 * 1024)
      expect(blob_storage_client).to receive(:delete_object).with(bucket:, key: two_gib_cache.blob_key)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(hundred_nineteen_gib_cache).to exist
      expect(two_gib_cache).not_to exist
    end

    it "sets no_cache_since when cache entries become empty" do
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(repository.reload.no_cache_since).to eq(now)
    end

    it "does not overwrite no_cache_since if already set" do
      purged_at = now - 3 * 24 * 60 * 60
      repository.update(no_cache_since: purged_at)
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(repository.reload.no_cache_since).to eq(purged_at)
    end

    it "deletes blob storage if cache has been empty for more than 7 days" do
      repository.update(no_cache_since: now - 8 * 24 * 60 * 60)
      expect(nx.github_repository).to receive(:destroy_blob_storage)
      expect { nx.cleanup_cache }.to nap(5 * 60)
    end

    it "does not delete blob storage if cache has been empty for less than 7 days" do
      repository.update(no_cache_since: now - 3 * 24 * 60 * 60)
      expect(nx.github_repository).not_to receive(:destroy_blob_storage)
      expect { nx.cleanup_cache }.to nap(5 * 60)
    end

    it "naps for the given polling interval" do
      expect { nx.cleanup_cache(polling_interval: 15 * 60) }.to nap(15 * 60)
    end

    it "clears no_cache_since when cache entries exist" do
      repository.update(no_cache_since: now - 1 * 24 * 60 * 60)
      create_cache_entry
      expect { nx.cleanup_cache }.to nap(5 * 60)
      expect(repository.reload.no_cache_since).to be_nil
    end
  end

  describe "#wait" do
    it "hibernates if the repository has not had runners" do
      repository.update(last_job_at: now - described_class::BACKDATE_LAST_JOB_AT)
      expect(nx).not_to receive(:check_queued_jobs)
      expect { nx.wait }.to nap(60 * 60 * 24 * 365 * 1000)
    end

    it "runs through the strand, using a transaction only around the start_transaction block" do
      repository.update(access_key: "key")
      expect(Config).to receive(:enable_github_workflow_poller).and_return(false)
      transaction_started = false
      allow(Prog::Base).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        transaction_started = true
        m.call(**kwargs, &block)
      end
      st = nx.strand
      expect(st).to receive(:prog_class).and_return(class_double(nx.class, new: nx))
      expect(nx.github_repository).to receive(:cache_entries_dataset).and_wrap_original do |m|
        expect(transaction_started).to be false
        m.call
      end.at_least(:once)
      expect(nx.github_repository).to receive(:update).and_wrap_original do |m, **kwargs|
        expect(transaction_started).to be true
        m.call(**kwargs)
      end
      expect(st.unsynchronized_run).to be_a Prog::Base::Nap
      expect(transaction_started).to be true
      expect(repository.reload.no_cache_since).to eq(now)
      expect(st.reload.schedule).to be_within(5).of(now + 5 * 60)
    end

    it "alternates between checking queued jobs and cache usage" do
      repository.update(access_key: "key")
      called = []
      expect(nx).to receive(:check_queued_jobs).with(nap_seconds: 0).twice do |nap_seconds:|
        called << :check_queued_jobs
        nx.nap(nap_seconds)
      end
      expect(nx).to receive(:cleanup_cache).with(no_args) do
        called << :cleanup_cache
        nx.nap(nx.polling_interval)
      end
      expect { nx.wait }.to nap(0)
      expect(nx.strand.stack[0]["skip_check_queued_jobs"]).to be true
      expect { nx.wait }.to nap(5 * 60)
      expect(nx.strand.stack[0]["skip_check_queued_jobs"]).to be false
      expect { nx.wait }.to nap(0)
      expect(called).to eq [:check_queued_jobs, :cleanup_cache, :check_queued_jobs]
    end

    it "hops to reset_blob_storage if the semaphore is set" do
      nx.incr_reset_blob_storage
      expect { nx.wait }.to hop("reset_blob_storage")
    end

    it "does not check queued jobs but check cache usage if 6 hours passed from the last job" do
      repository.update(access_key: "key", last_job_at: now - 7 * 60 * 60)
      expect(nx).not_to receive(:check_queued_jobs)
      expect(nx).to receive(:cleanup_cache).with(polling_interval: 15 * 60)
      expect { nx.wait }.to nap(15 * 60)
    end

    it "does not check queued jobs or cache usage if 6 hours passed from the last job and there is no access key" do
      repository.update(last_job_at: now - 7 * 60 * 60)
      expect(nx).not_to receive(:check_queued_jobs)
      expect(nx).not_to receive(:cleanup_cache)
      expect { nx.wait }.to nap(15 * 60)
    end

    it "checks queued jobs every call if there is no access key" do
      expect(nx).to receive(:check_queued_jobs).with(nap_seconds: nil).twice
      expect(nx).not_to receive(:cleanup_cache)
      expect { nx.wait }.to nap(5 * 60)
      expect { nx.wait }.to nap(5 * 60)
    end

    it "does not destroys repository and if not found but has active runners" do
      GithubRunner.create(repository_id: repository.id, repository_name: "ubicloud/ubicloud", label: "ubicloud")
      expect(nx).to receive(:check_queued_jobs).and_raise(Octokit::NotFound)
      expect { nx.wait }.to nap(5 * 60)
      expect(Semaphore.where(strand_id: repository.id, name: "destroy").count).to eq(0)
    end

    it "destroys repository and if not found" do
      expect(nx).to receive(:check_queued_jobs).and_raise(Octokit::NotFound)
      expect { nx.wait }.to nap(0)
      expect(Semaphore.where(strand_id: repository.id, name: "destroy").count).to eq(1)
    end

    it "does not poll if it is disabled" do
      expect(Config).to receive(:enable_github_workflow_poller).and_return(false)
      expect(nx).not_to receive(:check_queued_jobs)

      expect { nx.wait }.to nap(5 * 60)
    end

    it "checks cache usage without polling if polling is disabled and there is an access key" do
      repository.update(access_key: "key")
      expect(Config).to receive(:enable_github_workflow_poller).and_return(false)
      expect(nx).not_to receive(:check_queued_jobs)
      expect(nx).to receive(:cleanup_cache)

      expect { nx.wait }.to nap(5 * 60)
    end
  end

  describe "#reset_blob_storage" do
    it "registers a deadline that scales with the cache entries and hops to recreate_blob_storage" do
      GithubCacheEntry.create(repository_id: repository.id, key: "k1", version: "v1", scope: "main", upload_id: "upload-1", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      expect { nx.reset_blob_storage }.to hop("recreate_blob_storage")
      expect(Time.new(nx.deadline_at)).to be_within(5).of(now + 401)
    end
  end

  describe "#recreate_blob_storage" do
    let(:blob_storage_client) { instance_double(Aws::S3::Client) }
    let(:cloudflare_client) { instance_double(CloudflareClient) }
    let(:no_uploads) { instance_double(Aws::S3::Types::ListMultipartUploadsOutput, uploads: []) }

    before do
      allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
      allow(CloudflareClient).to receive(:new).and_return(cloudflare_client)
    end

    it "destroys cache entries, napping if past the deadline, then the blob storage, creates a new one, and hops to wait" do
      installation.update(allocator_preferences: {"location_filter" => [Location::LEASEWEB_WDC02_ID]})
      repository.update(access_key: "access-key")
      nx.incr_reset_blob_storage
      entry = GithubCacheEntry.create(repository_id: repository.id, key: "k1", version: "v1", scope: "main", upload_id: "upload-1", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      expect(blob_storage_client).to receive(:delete_object).with(bucket: repository.bucket_name, key: entry.blob_key)
      expect(nx).to receive(:clock_time).and_return(0, 21, 0)
      expect { nx.recreate_blob_storage }.to nap(0)
      expect(entry.exists?).to be(false)

      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(no_uploads)
      expect(blob_storage_client).to receive(:delete_bucket).with(bucket: repository.bucket_name)
      expect(cloudflare_client).to receive(:delete_token).with("access-key")
      new_bucket_name = "#{repository.ubid}-enam"
      expect(blob_storage_client).to receive(:create_bucket).with({bucket: new_bucket_name, create_bucket_configuration: {location_constraint: "enam"}})
      expect { nx.recreate_blob_storage }.to hop("wait")
      repository.reload
      expect(repository.bucket_name).to eq(new_bucket_name)
      expect(repository.access_key).to eq(GithubRepository::TEMPORARY_CREDENTIALS)
      expect(Semaphore.where(strand_id: repository.id, name: "reset_blob_storage").count).to eq(0)
    end

    it "naps if a cache entry is saved before the bucket is deleted" do
      repository.update(access_key: "access-key")
      expect(blob_storage_client).to receive(:list_multipart_uploads).and_return(no_uploads)
      expect(blob_storage_client).to receive(:delete_bucket).and_raise(Aws::S3::Errors::BucketNotEmpty.new(nil, nil))
      expect { nx.recreate_blob_storage }.to nap(5)
      expect(repository.reload.access_key).to eq("access-key")
    end

    it "hops to wait if the repository has no blob storage" do
      nx.incr_reset_blob_storage
      expect { nx.recreate_blob_storage }.to hop("wait")
      expect(Semaphore.where(strand_id: repository.id, name: "reset_blob_storage").count).to eq(0)
    end
  end

  describe "#destroy" do
    it "decrements destroy and hops to wait_runs_jobs_finished" do
      nx.incr_destroy
      expect { nx.destroy }.to hop("wait_runs_jobs_finished")
      expect(Semaphore.where(strand_id: repository.id, name: "destroy").count).to eq(0)
    end

    it "schedules the strands of the repository's active workflow runs to run immediately" do
      t = Time.now
      later = t + 60 * 60
      run = create_active_workflow_run
      run_st = Strand.create_with_id(run, prog: "Github::GithubActiveWorkflowRunNexus", label: "start", schedule: later)
      other_repository = described_class.assemble(installation, "ubicloud/other", "main").subject
      other_run = create_active_workflow_run(repository: other_repository, run_id: 8888888)
      other_run_st = Strand.create_with_id(other_run, prog: "Github::GithubActiveWorkflowRunNexus", label: "start", schedule: later)

      expect { nx.destroy }.to hop("wait_runs_jobs_finished")
      expect(run_st.reload.schedule).to be_within(5).of(t)
      expect(other_run_st.reload.schedule).to be_within(5).of(later)
    end
  end

  def create_active_workflow_run(repository: self.repository, run_id: 7777777)
    GithubActiveWorkflowRun.create(
      installation_id: installation.id,
      repository_id: repository.id,
      repository_name: "test-user/my-repo",
      run_id:,
      run_attempt: 1,
      create_date: Time.now.utc.to_date,
      head_branch: "test-branch",
      head_repository_full_name: "test-user/my-repo",
      event: "push",
      status: "queued",
      display_title: "CI",
      commit_message: "cm",
      actor_login: "al",
      cache_scope: "test-branch",
    )
  end

  describe "#wait_runs_jobs_finished" do
    it "naps if has active runner" do
      GithubRunner.create(repository_id: repository.id, repository_name: "ubicloud/ubicloud", label: "ubicloud")
      expect { nx.wait_runs_jobs_finished }.to nap(2 * 60)
      expect(nx.deadline_at).to be_nil
    end

    it "naps if has active workflow run" do
      create_active_workflow_run
      expect { nx.wait_runs_jobs_finished }.to nap(2 * 60)
      expect(nx.deadline_at).to be_nil
    end

    it "registers a deadline that scales with the cache entries and hops to destroy_cache_entries" do
      GithubCacheEntry.create(repository_id: repository.id, key: "k1", version: "v1", scope: "main", upload_id: "upload-1", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      expect { nx.wait_runs_jobs_finished }.to hop("destroy_cache_entries")
      expect(Time.new(nx.deadline_at)).to be_within(5).of(now + 401)
    end
  end

  describe "#destroy_cache_entries" do
    it "does not destroy if has active runner" do
      GithubRunner.create(repository_id: repository.id, repository_name: "ubicloud/ubicloud", label: "ubicloud")
      expect { nx.destroy_cache_entries }.to nap(2 * 60)
      expect(repository).to exist
    end

    it "does not destroy if has active workflow run" do
      create_active_workflow_run
      expect { nx.destroy_cache_entries }.to nap(2 * 60)
      expect(repository).to exist
    end

    it "naps after destroying a cache entry if past the deadline, then destroys blob storage if has one" do
      repository.update(access_key: "access_key")
      entries = Array.new(2) do
        GithubCacheEntry.create(repository_id: repository.id, key: "k#{it}", version: "v#{it}", scope: "main", upload_id: "upload-#{it}", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      end
      blob_storage_client = instance_double(Aws::S3::Client)
      allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
      entries.each do |entry|
        expect(blob_storage_client).to receive(:delete_object).with(bucket: repository.bucket_name, key: entry.blob_key)
      end
      expect(nx.github_repository).to receive(:destroy_blob_storage)

      expect(nx).to receive(:clock_time).and_return(0, 21, 0, 21, 0)
      expect { nx.destroy_cache_entries }.to nap(0)
      expect(repository.cache_entries_dataset.count).to eq 1
      expect { nx.destroy_cache_entries }.to nap(0)
      expect(repository.cache_entries_dataset.count).to eq 0
      expect { nx.destroy_cache_entries }.to exit({"msg" => "github repository destroyed"})
      expect(repository).not_to exist
    end

    it "destroys all cache entries, blob storage, and repository in a single run if under the deadline" do
      repository.update(access_key: "access_key")
      entries = Array.new(2) do
        GithubCacheEntry.create(repository_id: repository.id, key: "k#{it}", version: "v#{it}", scope: "main", upload_id: "upload-#{it}", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      end
      blob_storage_client = instance_double(Aws::S3::Client)
      allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
      entries.each do |entry|
        expect(blob_storage_client).to receive(:delete_object).with(bucket: repository.bucket_name, key: entry.blob_key)
      end
      expect(nx.github_repository).to receive(:destroy_blob_storage)

      expect { nx.destroy_cache_entries }.to exit({"msg" => "github repository destroyed"})
      expect(entries[0]).not_to exist
      expect(entries[1]).not_to exist
      expect(repository).not_to exist
    end

    it "finalizes the cache storage billing record" do
      repository.update_extra_cache_storage_gib(300)
      record = repository.reload.active_billing_record
      record.update(span: Sequel.pg_range((now - 60 * 60)..nil))
      expect { nx.destroy_cache_entries }.to exit({"msg" => "github repository destroyed"})
      expect(record.reload.span.unbounded_end?).to be(false)
      expect(repository).not_to exist
    end

    it "destroys cache entries outside of a transaction and destroys the repository inside a transaction" do
      entry = GithubCacheEntry.create(repository_id: repository.id, key: "k1", version: "v1", scope: "main", upload_id: "upload-123", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      st = nx.strand
      st.update(label: "destroy_cache_entries")
      repository.incr_destroying
      in_transaction = false
      allow(Prog::Base).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        in_transaction = true
        m.call(**kwargs, &block)
      ensure
        in_transaction = false
      end
      blob_storage_client = instance_double(Aws::S3::Client)
      allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
      expect(blob_storage_client).to receive(:delete_object) do
        expect(in_transaction).to be false
      end
      destroyed = []
      expect(DeletedRecord).to receive(:new).twice.and_wrap_original do |m, **kwargs|
        destroyed << [kwargs[:model_name], in_transaction]
        m.call(**kwargs)
      end

      st.unsynchronized_run
      expect(entry).not_to exist
      expect(repository).not_to exist
      expect(destroyed).to eq [["GithubCacheEntry", false], ["GithubRepository", true]]
    end

    it "deletes resource and pops" do
      expect { nx.destroy_cache_entries }.to exit({"msg" => "github repository destroyed"})
      expect(repository.exists?).to be false
    end
  end

  describe "#cache_entry_deletion_budget" do
    it "allows 400 seconds plus a second per cache entry of the repository" do
      other_repository = GithubRepository.create(name: "ubicloud/other", last_job_at: Time.now, installation_id: installation.id)
      GithubCacheEntry.create(repository_id: other_repository.id, key: "k1", version: "v1", scope: "main", upload_id: "upload-other", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      2.times do
        GithubCacheEntry.create(repository_id: repository.id, key: "k#{it}", version: "v1", scope: "main", upload_id: "upload-#{it}", committed_at: Time.now, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b")
      end
      expect(nx.cache_entry_deletion_budget).to eq 402
    end
  end
end

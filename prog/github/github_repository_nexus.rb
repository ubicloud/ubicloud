# frozen_string_literal: true

class Prog::Github::GithubRepositoryNexus < Prog::Base
  subject_is :github_repository
  frame_accessor :skip_check_queued_jobs

  RUNNER_START_WINDOW = 60.0
  BACKDATE_LAST_JOB_AT = (60 * 60 * 24 * 365.2425 * 1000 + 12 * 60 * 60)
  UPDATE_SCHEDULE = Sequel::Qualifier.new(:strand).transform(Strand::SCHEDULE_NO_LATER_THAN_NOW)

  def self.repository_id(installation, name, default_branch, update_last_job_at: true)
    if (repository = GithubRepository.first(installation_id: installation.id, name:))
      cutoff = Time.now - 3600

      # If not updating last job at, make no changes to repository if it exists.
      if update_last_job_at && ((repository.last_job_at < cutoff) || (default_branch && repository.default_branch != default_branch))
        # Either last job not recent or default branch changed, update repository
        h = {last_job_at: Sequel::CURRENT_TIMESTAMP}
        cond = Sequel[:last_job_at] < cutoff
        if default_branch
          h[:default_branch] = default_branch
          cond |= Sequel.|({default_branch: nil}, Sequel.~(default_branch:))
        end

        # Protect against concurrent calls, ensuring only one succeeds. Concurrent calls are
        # frequent in the case where this branch is taken, since a single workflow run will
        # enqueue a bunch of jobs for the same repository.
        if repository.this.where(cond).update(h) == 1 # simplecov:disable
          # Only update repository strand if the repository update succeeded
          repository.strand_dataset.update(schedule: UPDATE_SCHEDULE)
        end
      end

      repository.id
    else
      # Repository doesn't exist, create it
      assemble(installation, name, default_branch, update_last_job_at:).id
    end
  end

  def self.assemble(installation, name, default_branch, update_last_job_at: true)
    last_job_at = Time.now.utc
    last_job_at -= BACKDATE_LAST_JOB_AT unless update_last_job_at

    DB.transaction do
      repository = GithubRepository.new(installation_id: installation.id, name:, default_branch:, last_job_at:)
      repository.skip_auto_validations(:unique) do
        updates = {}
        updates[:last_job_at] = if update_last_job_at
          Sequel.case({(Sequel[:github_repository][:last_job_at] < GithubRepository::NO_RUNNER_LAST_JOB_CUTOFF) => last_job_at + 60}, last_job_at)
        else
          Sequel[:github_repository][:last_job_at]
        end
        updates[:default_branch] = default_branch if default_branch
        repository.insert_conflict(target: [:installation_id, :name], update: updates).save_changes
      end

      if update_last_job_at && repository.last_job_at > last_job_at + 30
        update = {schedule: UPDATE_SCHEDULE}
      end

      Strand.new(prog: "Github::GithubRepositoryNexus", label: "wait") { it.id = repository.id }
        .insert_conflict(target: :id, update:).save_changes
    end
  end

  def transaction_around_run?
    false
  end

  # We dynamically adjust the polling interval based on the remaining rate
  # limit. It's 5 minutes by default, but it can be increased if the rate limit
  # is low.
  def polling_interval
    @polling_interval ||= 5 * 60
  end

  def clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def check_queued_jobs(nap_seconds:)
    project = github_repository.installation.project
    unless project.active?
      @polling_interval = 24 * 60 * 60
      return
    end
    return if project.cutoff?

    deadline = if (apoptosis_at = Thread.current[:apoptosis_at])
      apoptosis_at - 30
    else
      clock_time + 60
    end

    client = github_repository.installation.client(auto_paginate: true)
    created_after = (Time.now - 7 * 24 * 60 * 60).utc.strftime("%Y-%m-%d")
    queued_runs = client.repository_workflow_runs(github_repository.name, {status: "queued", created: ">=#{created_after}"})[:workflow_runs]
    Clog.emit("polled queued runs", {polled_queued_runs: {repository_name: github_repository.name, count: queued_runs.count, oldest_run_at: queued_runs.map { it[:created_at] }.min}})

    # We check the rate limit after the first API call to avoid unnecessary API
    # calls to fetch only the rate limit. Every response includes the rate limit
    # information in the headers.
    rate_limit = client.rate_limit
    remaining_quota = rate_limit.remaining / rate_limit.limit.to_f
    if remaining_quota < 0.1
      Clog.emit("low remaining quota", {low_remaining_quota: {repository_name: github_repository.name, limit: rate_limit.limit, remaining: rate_limit.remaining}})
      @polling_interval = (rate_limit.resets_at - Time.now).to_i
      return
    end

    queued_labels = Hash.new(0)
    queued_runs.first(200).each do |run|
      break if deadline < clock_time
      jobs = client.workflow_run_attempt_jobs(github_repository.name, run[:id], run[:run_attempt])[:jobs]

      jobs.each do |job|
        next if job[:status] != "queued"
        if (label = job[:labels].find { Github.runner_labels.key?(it) })
          queued_labels[[label, label]] += 1 # Actual label is the same as the label for predefined labels
        elsif (custom_label = GithubCustomLabel.first(installation_id: github_repository.installation.id, name: job[:labels]))
          queued_labels[[custom_label.name, custom_label.alias_for]] += 1
        end
      end
    end

    start_transaction do
      required_runners = queued_labels.filter_map do |(actual_label, label), count|
        # Remove workflow_job: nil after all GithubRunner have job_id set if workflow_job set
        idle_runner_count = github_repository.runners_dataset.where(actual_label:, workflow_job: nil, job_id: nil).count

        # The calculation of the required_runner_count isn't atomic because it
        # requires multiple API calls and database queries. However, it will
        # eventually settle on the correct value. If we create more runners than
        # necessary, the excess will be recycled after 5 minutes at no extra cost
        # to the customer. If fewer runners are created than needed, the system
        # will generate more in the next cycle.
        next if (required_runner_count = count - idle_runner_count) <= 0

        Clog.emit("extra runner needed", {needed_extra_runner: {repository_name: github_repository.name, label:, actual_label:, count: required_runner_count}})
        [actual_label, label, required_runner_count]
      end

      # The quota check of runners isn't atomic, so runners starting at the same
      # time can all pass it together. Spread their start over a time window to
      # let each runner see the usage of the previous ones.
      total_runner_count = required_runners.sum { it[2] }
      start_interval = [1.0, RUNNER_START_WINDOW / total_runner_count].min
      schedule = Time.now
      required_runners.each do |actual_label, label, required_runner_count|
        required_runner_count.times do
          Prog::Github::GithubRunnerNexus.assemble(
            github_repository.installation,
            repository_name: github_repository.name,
            label:,
            actual_label:,
            schedule:,
            repository_id: github_repository.id,
          )
          schedule += start_interval
        end
      end
      unless required_runners.empty?
        github_repository.this.update(last_job_at: Sequel::CURRENT_TIMESTAMP)
      end

      nap(nap_seconds || ((remaining_quota < 0.5) ? 15 * 60 : 5 * 60))
    end
  end

  def cleanup_cache(polling_interval: self.polling_interval)
    # Destroy cache entries not accessed in last 7 days or
    # created more than 7 days ago and not accessed yet.
    seven_days_ago = Time.now - 7 * 24 * 60 * 60
    cond = Sequel.expr { (last_accessed_at < seven_days_ago) | ((last_accessed_at =~ nil) & (created_at < seven_days_ago)) }
    github_repository.cache_entries_dataset
      .limit(200)
      .destroy_where(cond)

    # Destroy cache entries still uncommitted 30 minutes after their upload URLs expired.
    cond = Sequel.expr(committed_at: nil)
    github_repository.cache_entries_dataset
      .where { created_at < Time.now - GithubCacheEntry.presigned_url_expires_in - 30 * 60 }
      .limit(200)
      .destroy_where(cond)

    # Destroy uncommitted cache entries whose runner is gone, as nothing can finish their upload.
    github_repository.cache_entries_dataset
      .exclude(GithubRunner.where(id: Sequel[:github_cache_entry][:created_by]).exists)
      .limit(200)
      .destroy_where(cond)

    # Destroy least recently used cache entries if the total usage exceeds the limit.
    dataset = github_repository.cache_entries_dataset.exclude(size: nil)
    total_usage = dataset.sum(:size).to_i
    storage_limit = github_repository.cache_storage_gib * 1024 * 1024 * 1024
    if total_usage > storage_limit
      dataset.order(Sequel.function(:coalesce, :last_accessed_at, :created_at)).limit(200).eager(:repository).all do |oldest_entry|
        oldest_entry.destroy
        total_usage -= oldest_entry.size
        break if total_usage <= storage_limit
      end
    end

    start_transaction do
      if github_repository.cache_entries.empty?
        if !github_repository.no_cache_since
          github_repository.update(no_cache_since: Time.now)
        elsif github_repository.no_cache_since < seven_days_ago
          Clog.emit("Deleting empty bucket and tokens", {deleting_empty_bucket: {repository_name: github_repository.name}})
          github_repository.destroy_blob_storage
        end
      elsif github_repository.no_cache_since
        github_repository.update(no_cache_since: nil)
      end

      nap polling_interval
    end
  end

  label def wait
    if github_repository.last_job_at < GithubRepository::NO_RUNNER_LAST_JOB_CUTOFF
      hibernate
    end

    when_reset_blob_storage_set? { hop_reset_blob_storage }

    if Time.now - github_repository.last_job_at > 6 * 60 * 60
      cleanup_cache(polling_interval: 15 * 60) if github_repository.access_key
      nap(15 * 60)
    end

    if Config.enable_github_workflow_poller
      if skip_check_queued_jobs
        self.skip_check_queued_jobs = false
        cleanup_cache
      else
        self.skip_check_queued_jobs = true if github_repository.access_key
        begin
          check_queued_jobs(nap_seconds: (0 if github_repository.access_key))
        rescue Octokit::NotFound
          Clog.emit("not found repository", {not_found_repository: {repository_name: github_repository.name}})
          if github_repository.runners_dataset.empty?
            allow_database_modifications!
            github_repository.incr_destroy
            nap 0
          end
        end
      end
    elsif github_repository.access_key
      cleanup_cache
    end

    nap polling_interval
  end

  label def reset_blob_storage
    register_deadline("wait", cache_entry_deletion_budget, message: "finish resetting blob storage")
    hop_recreate_blob_storage
  end

  label def recreate_blob_storage
    if github_repository.access_key
      destroy_next_cache_entries
      allow_database_modifications!

      begin
        github_repository.destroy_blob_storage
      rescue Aws::S3::Errors::BucketNotEmpty
        nap 5
      end

      start_transaction do
        github_repository.setup_blob_storage
        decr_reset_blob_storage
        hop_wait
      end
    end

    start_transaction do
      decr_reset_blob_storage
      hop_wait
    end
  end

  label def destroy
    start_transaction do
      decr_destroy
      Strand
        .where(id: github_repository.active_workflow_runs_dataset.select(:id))
        .update(schedule: Strand::SCHEDULE_NO_LATER_THAN_NOW)
      hop_wait_runs_jobs_finished
    end
  end

  label def wait_runs_jobs_finished
    nap_if_runs_or_jobs
    register_deadline(nil, cache_entry_deletion_budget, message: "finish destroying")
    hop_destroy_cache_entries
  end

  label def destroy_cache_entries
    destroy_next_cache_entries
    nap_if_runs_or_jobs
    github_repository.destroy_blob_storage if github_repository.access_key

    start_transaction do
      github_repository.active_billing_record&.finalize
      github_repository.destroy
      pop "github repository destroyed"
    end
  end

  def nap_if_runs_or_jobs
    unless github_repository.runners_dataset.empty? && github_repository.active_workflow_runs_dataset.empty?
      Clog.emit("Cannot destroy repository with active runners or workflow runs", {not_destroyed_repository: {repository_name: github_repository.name}})
      nap 2 * 60
    end
  end

  def cache_entry_deletion_budget
    400 + github_repository.cache_entries_dataset.count
  end

  def destroy_next_cache_entries
    deadline = clock_time + 20
    while (entry = github_repository.cache_entries_dataset.first)
      entry.use_transactions = false
      allow_database_modifications!
      entry.delete_blob_storage
      entry.destroy
      nap 0 unless clock_time < deadline
    end
  end
end

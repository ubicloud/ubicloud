# frozen_string_literal: true

require_relative "../../model"

class GithubRunner < Sequel::Model
  one_to_one :strand, key: :id
  many_to_one :installation, class: :GithubInstallation
  many_to_one :repository, class: :GithubRepository, read_only: true
  many_to_one :vm, read_only: true
  one_through_one :project, join_table: :github_installation, left_key: :id, left_primary_key: :installation_id, read_only: true
  many_to_one :active_workflow_run, class: :GithubActiveWorkflowRun, key: [:repository_id, :run_id, :run_attempt], primary_key: [:repository_id, :run_id, :run_attempt], read_only: true
  many_to_one :completed_workflow_run, class: :GithubCompletedWorkflowRun, key: [:repository_id, :run_id, :run_attempt], primary_key: [:repository_id, :run_id, :run_attempt], read_only: true

  plugin ResourceMethods, encrypted_columns: :encoded_jit_config, redacted_columns: :workflow_job
  plugin SemaphoreMethods, :destroy, :skip_deregistration, :not_upgrade_premium, :spill_over, :spare_runner_provisioned, :stop_metrics

  NOT_VM_ALLOCATED_RUNNER_LABELS = %w[start wait_concurrency_limit apply_custom_label_quota].freeze

  def self.victoria_metrics_client
    VictoriaMetricsResource.client_for_project(Config.github_runner_metrics_project_id)
  end

  def self.alien_location_ids
    [Config.github_runner_aws_location_id, Config.github_runner_gcp_location_id].compact
  end

  dataset_module do
    def total_active_runner_vcpus
      left_join(:strand, id: Sequel[:github_runner][:id])
        .exclude(Sequel[:strand][:label] => NOT_VM_ALLOCATED_RUNNER_LABELS)
        .select_map(Sequel[:github_runner][:label])
        .sum { Github.runner_labels[it]["vcpus"] }
    end

    def metal_active_runner_vcpus
      ds = self
      unless (alien_location_ids = GithubRunner.alien_location_ids).empty?
        ds = ds.where(Sequel.~(location_id: alien_location_ids) | {location_id: nil})
      end
      ds.total_active_runner_vcpus
    end

    def aws_active_runner_vcpus
      return 0 unless (aws_location_id = Config.github_runner_aws_location_id)
      where(location_id: aws_location_id)
        .total_active_runner_vcpus
    end

    # Ready alien runners of projects with runner metrics. Without a host
    # agent, monitor exports their metrics directly.
    def alien_metrics_targets
      exclude(ready_at: nil)
        .where(location_id: GithubRunner.alien_location_ids)
        .where(project: Project.where(Sequel.pg_jsonb_op(:feature_flags).get_text("github_runner_metrics") => "true"))
        .exclude(Semaphore.where(strand_id: Sequel[:github_runner][:id], name: "stop_metrics").exists)
    end
  end

  def self.aws_vm_usage(arch: nil)
    return [0, 0] unless (location_id = Config.github_runner_aws_location_id)
    ds = Vm.where(project_id: Config.github_runner_service_project_id, location_id:)
    ds = ds.where(arch:) if arch
    ds.get([
      Sequel.function(:coalesce, Sequel.function(:sum, :vcpus), 0).as(:vcpus),
      Sequel.function(:count).*.as(:runners),
    ])
  end

  def label_data
    @label_data ||= Github.runner_labels[label]
  end

  def repository_url
    "http://github.com/#{repository_name}"
  end

  def run_url
    "#{repository_url}/actions/runs/#{run_id}"
  end

  def job_url
    "#{run_url}/job/#{job_id}"
  end

  def runner_url
    "#{repository_url}/settings/actions/runners/#{runner_id}" if runner_id
  end

  def observe_duration(stage, duration, concurrency_limited:)
    ControlPlaneMetrics.observe_github_runner(stage:, vm_size: label_data.fetch("vm_size"), arch: label_data.fetch("arch"), concurrency_limited:, duration:)
  end

  def log_duration(message, duration)
    values = {ubid:, label:, repository_name:, duration: duration.round(3), conclusion:}
    if vm
      values.merge!(vm_ubid: vm.ubid, arch: vm.arch, cores: vm.cores, vcpus: vm.vcpus, boot_image: vm.vm_storage_volumes.first&.boot_image&.version || vm.boot_image)
      if (vhost_block_backend_version = vm.vm_storage_volumes.first&.vhost_block_backend&.version)
        values[:vhost_block_backend_version] = vhost_block_backend_version
      end
      if (ch_version = vm.strand&.stack&.dig(0, "ch_version"))
        values[:ch_version] = ch_version
      end
      if vm.vm_host
        values[:vm_host_ubid] = vm.vm_host.ubid
        values[:data_center] = vm.vm_host.data_center
      end
      values[:instance_id] = vm.aws_instance.instance_id if vm.aws_instance
      values[:vm_pool_ubid] = VmPool[vm.pool_id].ubid if vm.pool_id
    end
    Clog.emit(message, {message => values})
  end

  def provision_spare_runner(force: false)
    unless force
      return if spare_runner_provisioned_set? || project.cutoff?
    end
    incr_spare_runner_provisioned
    Prog::Github::GithubRunnerNexus.assemble(installation, repository_name:, label:).subject
  end

  def completed?
    false
  end

  def custom_label
    GithubCustomLabel.first(name: actual_label, installation_id:)
  end

  def strand_label
    strand&.label
  end

  # Metrics export of alien runners, which have no host agent.
  def metrics_config
    {project_id: Config.github_runner_metrics_project_id}
  end

  # The session holds only the connection: monitor renews it after failures,
  # and the ring's position and whether collection stopped outlive that.
  def init_metrics_export_session
    {ssh_session: nil}
  end

  def ring_state
    @ring_state ||= {last_seq: 0, failures: 0, read_at: nil, stopped: false}
  end

  # Exports at most every ALIEN_READ_INTERVAL, when there is a free slot, as
  # the guest controls how long it takes.
  def export_metrics(session:, tsdb_client:)
    # The VM is destroyed before monitor's next scan drops the runner.
    return 0 if ring_state[:stopped] || !vm

    unless tsdb_client
      Clog.emit("VictoriaMetrics server is not configured for GitHub runner metrics.")
      return 0
    end
    return 0 if (read_at = ring_state[:read_at]) && Process.clock_gettime(Process::CLOCK_MONOTONIC) - read_at < GithubRunnerMetrics::ALIEN_READ_INTERVAL
    return 0 unless (slot = GithubRunnerMetrics::ALIEN_EXPORT_SLOTS.pop(timeout: 0))

    begin
      export_ring(session, tsdb_client)
    ensure
      GithubRunnerMetrics::ALIEN_EXPORT_SLOTS.push(slot)
    end
  end

  # Returns the number of samples. The guest controls the ring file and its
  # reading, so invalid data, too much of it, failing to answer or failing to
  # be reached stop collection.
  def export_ring(session, tsdb_client)
    samples, newest_seq = read_ring(session)
  rescue GithubRunnerMetrics::Entry::Invalid, Sshable::SshOutputTooLarge => ex
    Semaphore.incr(id, :stop_metrics, wake: false)
    stop_collecting(session, ex)
  rescue *GithubRunnerMetrics::ALIEN_READ_FAILURES => ex
    session.delete(:ssh_session)&.shutdown!
    ring_state[:failures] += 1
    # The VM is destroyed when the job ends, before monitor drops the runner.
    if Vm.where(id: vm_id).empty?
      ring_state[:stopped] = true
    elsif ring_state[:failures] == GithubRunnerMetrics::ALIEN_MAX_FAILURES
      stop_collecting(session, ex)
    end
    0
  else
    ring_state[:failures] = 0
    tsdb_client.import_prometheus(VictoriaMetrics::Client::Scrape.new(time: Time.now, samples:)) unless samples.empty?
    ring_state[:last_seq] = newest_seq
    samples.count("\n")
  end

  def stop_collecting(session, ex)
    Clog.emit("Stopped collecting runner metrics", {runner_metrics_stopped: {ubid:, reason: ex.message}})
    session.delete(:ssh_session)&.shutdown!
    ring_state[:stopped] = true
    0
  end

  # Reads the ring lines newer than the last seq read, at most as many as the
  # guest writer can write since the last read, or at first since the VM was
  # created, as its ring starts empty.
  def read_ring(session)
    ssh_session = session[:ssh_session] ||= vm.sshable.start_fresh_session
    last_seq, read_at = ring_state.values_at(:last_seq, :read_at)
    clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    elapsed = read_at ? clock - read_at : Time.now - vm.created_at
    max_new = (elapsed / GithubRunnerMetrics::Entry::MIN_SAMPLE_INTERVAL).to_i + 2
    reads = 0
    begin
      reads += 1
      output = vm.sshable.cmd(GithubRunnerMetrics::RING_FILE_READ_COMMAND, last_seq:, session: ssh_session, timeout: 10, max_output: GithubRunnerMetrics::Entry::RING_SIZE, log: false)
      result = GithubRunnerMetrics.parse_ring(output, {"ubicloud_resource_id" => ubid, "vm" => vm.ubid}, after: last_seq, max_new:)
    rescue GithubRunnerMetrics::Entry::Invalid
      # A line read while the guest writes it can be torn, so read once more.
      retry if reads == 1
      raise
    end
    ring_state[:read_at] = clock
    result
  end

  def has_workflow_job_info?
    # Can be changed to only job_id after all GitHubRunner with
    # with workflow_job set also have these other columns set
    !!(job_id || workflow_job)
  end

  def duration
    if ready_at && (started_at = job_started_at)
      ((completed_at || Time.now) - [ready_at, started_at].max).ceil
    end
  end

  def workflow_run_create_date
    unless (create_date = active_workflow_run_dataset.get(:create_date))
      today = Time.now.utc.to_date
      create_date = completed_workflow_run_dataset
        .where(create_date: (today - 6)..today)
        .get(:create_date)
    end

    create_date
  end

  # Methods below are temporary and can be removed after all GitHubRunner
  # with workflow_job set also have these other columns set

  def job_id
    super || (self.job_id = workflow_job&.[]("id"))
  end

  def run_id
    super || (self.run_id = workflow_job&.[]("run_id"))
  end

  def head_branch
    super || (self.head_branch = workflow_job&.[]("head_branch"))
  end

  def workflow_name
    super || (self.workflow_name = workflow_job&.[]("workflow_name"))
  end

  def job_name
    super || (self.job_name = workflow_job&.[]("name"))
  end

  def job_created_at
    if (res = super)
      return res
    end

    self.job_created_at = workflow_job&.[]("created_at")
    super
  end

  def job_started_at
    if (res = super)
      return res
    end

    self.job_started_at = workflow_job&.[]("started_at")
    super
  end

  def job_completed_at
    if (res = super)
      return res
    end

    self.job_completed_at = workflow_job&.[]("completed_at")
    super
  end

  def status
    super || (self.status = workflow_job&.[]("status"))
  end

  def conclusion
    super || (self.conclusion = workflow_job&.[]("conclusion"))
  end

  # Allow disabling use of DeletedRecord when destroying GithubRunner.
  # If we insert a GithubCompletedWorkflowJob, then there is no point
  # creating a DeletedRecord.
  def skip_deleted_record!
    @skip_deleted_record = true
  end

  private

  def create_deleted_record
    super unless @skip_deleted_record
  end
end

# Table: github_runner
# Columns:
#  id                 | uuid                     | PRIMARY KEY
#  installation_id    | uuid                     |
#  repository_name    | text                     | NOT NULL
#  label              | text                     | NOT NULL
#  vm_id              | uuid                     |
#  runner_id          | bigint                   |
#  created_at         | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  ready_at           | timestamp with time zone |
#  workflow_job       | jsonb                    |
#  repository_id      | uuid                     |
#  allocated_at       | timestamp with time zone |
#  billed_vm_size     | text                     |
#  actual_label       | text                     |
#  location_id        | uuid                     |
#  encoded_jit_config | text                     |
#  job_id             | bigint                   |
#  run_id             | bigint                   |
#  run_attempt        | smallint                 |
#  head_branch        | text                     |
#  workflow_name      | text                     |
#  job_name           | text                     |
#  completed_at       | timestamp with time zone |
#  job_created_at     | timestamp with time zone |
#  job_started_at     | timestamp with time zone |
#  job_completed_at   | timestamp with time zone |
#  status             | text                     |
#  conclusion         | text                     |
#  cache_scope        | text                     |
# Indexes:
#  github_runner_pkey                                          | PRIMARY KEY btree (id)
#  github_runner_vm_id_key                                     | UNIQUE btree (vm_id)
#  github_runner_installation_id_index                         | btree (installation_id)
#  github_runner_location_id_private_idx                       | btree (location_id) WHERE location_id IS NOT NULL AND (location_id <> ALL (ARRAY['caa7a807-36c5-8420-a75c-f906839dad71'::uuid, '1f214853-0bc4-8020-b910-dffb867ef44f'::uuid, '6b9ef786-b842-8420-8c65-c25e3d4bdf3d'::uuid, 'e0865080-9a3d-8020-a812-f5817c7afe7f'::uuid]))
#  github_runner_repository_id_index                           | btree (repository_id)
#  github_runner_repository_id_run_id_run_attempt_job_id_index | btree (repository_id, run_id, run_attempt, job_id)
# Check constraints:
#  location_id_and_vm_id_set_together | (location_id IS NOT NULL AND vm_id IS NOT NULL OR location_id IS NULL AND vm_id IS NULL)
# Foreign key constraints:
#  github_runner_installation_id_fkey | (installation_id) REFERENCES github_installation(id)
#  github_runner_location_id_fkey     | (location_id) REFERENCES location(id)
#  github_runner_repository_id_fkey   | (repository_id) REFERENCES github_repository(id)

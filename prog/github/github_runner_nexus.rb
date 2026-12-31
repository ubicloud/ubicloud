# frozen_string_literal: true

require "forwardable"
require_relative "../../lib/net_ssh"

class Prog::Github::GithubRunnerNexus < Prog::Base
  subject_is :github_runner

  extend Forwardable

  def_delegators :github_runner, :installation, :vm, :label_data
  def_delegators :installation, :project

  frame_accessor :boot_bug_checked, :vm_family, :concurrency_limited

  SHOW_RUNNER_SCRIPT_SUBSTATE = "systemctl show -p SubState --value runner-script"
  RUNNER_SCRIPT_SUBSTATE_COMMAND = "sudo #{SHOW_RUNNER_SCRIPT_SUBSTATE} 2>/dev/null || #{SHOW_RUNNER_SCRIPT_SUBSTATE}".freeze

  KNOWN_KERNEL_BOOT_BUG_SIGNATURES = [
    "EXT4-fs error.*ext4_mb_generate_buddy.*block bitmap and bg descriptor inconsistent",
    "kernel BUG at arch/x86/kernel/alternative.c:[0-9]+",
    "GRUB_FORCE_PARTUUID set, attempting initrdless boot\\.\\s*$",
    "EFI stub: WARNING: Decompression failed: ZSTD-compressed data is corrupt",
    "EFI stub: ERROR: Failed to decompress kernel",
    "Failed to start cloud-init-main\\.service",
  ].freeze

  def self.assemble(installation, repository_name:, label:, actual_label: nil, default_branch: nil, schedule: nil, repository_id: nil)
    unless Github.runner_labels[label]
      fail "Invalid GitHub runner label: #{label}"
    end

    repository_id ||= Prog::Github::GithubRepositoryNexus.repository_id(installation, repository_name, default_branch)
    DB.transaction do
      github_runner = GithubRunner.create(
        installation_id: installation.id,
        repository_name:,
        repository_id:,
        label:,
        actual_label: actual_label || label,
      )

      Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start", **({schedule:} if schedule))
    end
  end

  def pick_vm
    # Pool VMs are provisioned in github-runners without installation context,
    # so allocate a fresh VM if the location preferences exclude github-runners,
    # or if the installation prefers specific server models.
    prefs = installation.allocator_preferences
    excludes_pool_location = prefs.values_at("location_filter", "location_preference").any? { it && !it.include?(Location::GITHUB_RUNNERS_ID) }
    metrics_enabled = project.get_ff_github_runner_metrics
    skip_pool = project.get_ff_skip_runner_pool || (alien_allowed? && github_runner.spill_over_set?) || excludes_pool_location || prefs["server_model_preference"]&.any? || metrics_enabled

    vm_size = if installation.premium_runner_enabled? || installation.free_runner_upgrade?
      "premium-#{label_data["vcpus"]}"
    else
      label_data["vm_size"]
    end
    pool = unless skip_pool
      VmPool.where(
        vm_size:,
        boot_image: label_data["boot_image"],
        location_id: Location::GITHUB_RUNNERS_ID,
        storage_size_gib: label_data["storage_size_gib"],
        arch:,
      ).first
    end

    if (picked_vm = pool&.pick_vm)
      return picked_vm
    end

    boot_image = label_data["boot_image"]
    location_id = Location::GITHUB_RUNNERS_ID
    size = label_data["vm_size"]
    alternative_families = []
    nested_virtualization = false
    gcp = false
    alien_ratio = project.get_ff_aws_alien_runners_ratio || 0
    if alien_allowed? && (github_runner.spill_over_set? || (support_alien? && rand < alien_ratio))
      # Neither cloud has a 30 vCPU size, so 30 vCPU runners get a 32 vCPU
      # instance, but the customer is still billed for 30 vCPUs.
      vcpus = (label_data["vcpus"] == 30) ? 32 : label_data["vcpus"]
      if (gcp = draw_gcp_spill?)
        Clog.emit("spilled runner to gcp", {gcp_spilled_runner: {label: github_runner.label, repository_name: github_runner.repository_name}})
        boot_image = Config.send(:"#{boot_image.tr("-", "_")}_x64_gce_image")
        location_id = Config.github_runner_gcp_location_id
        size = "n4d-standard-#{vcpus}"
        alternative_families = ["c4-standard-lssd"]
      else
        boot_image = Config.send(:"#{boot_image.tr("-", "_")}_#{arch}_aws_ami_version")
        location_id = Config.github_runner_aws_location_id
        if x64? && listed_repository?(project.get_ff_kvm_alien_runner_repositories)
          size = Option.aws_instance_type_name("m8i", vcpus)
          alternative_families = ["m7i"]
          nested_virtualization = true
        elsif runner_family == "premium"
          size = Option.aws_instance_type_name("m8a", vcpus)
          alternative_families = ["m7a"]
        elsif x64?
          size = Option.aws_instance_type_name("m8i", vcpus)
          alternative_families = ["m7i"]
        else
          size = Option.aws_instance_type_name("m7g", vcpus)
          alternative_families = ["m8g", "m9g"]
        end
      end
    end

    if location_id == Location::GITHUB_RUNNERS_ID && rand * 100 < Config.github_actions_ch_53_percent
      ch_version = "53.0"
    end
    runner_metrics = metrics_enabled && location_id == Location::GITHUB_RUNNERS_ID

    if gcp
      ps = PrivateSubnet.with_pk!(Config.github_runner_gcp_private_subnet_id)
    elsif location_id != Location::GITHUB_RUNNERS_ID
      unless (ps = installation_private_subnet(location_id))
        # Only the first runner of the installation creates the subnet. FOR NO KEY UPDATE lets webhooks keep
        # inserting runners, and the lock lasts until the label commits, so keep network requests out of it.
        installation.lock!(:no_key_update)
        unless (ps = installation_private_subnet(location_id))
          ps = Prog::Vnet::SubnetNexus.assemble(
            Config.github_runner_service_project_id,
            location_id:,
            allow_only_ssh: true,
            ipv4_range: "10.#{SecureRandom.random_number(1..255)}.0.0/17",
            aws_subnet_ipv4_range_size: 20,
          ).subject
          installation.add_private_subnet(ps)
        end
      end

      # The location holds one subnet of the installation, so use a dedicated one until this one is gone.
      ps = nil if ps.destroy_set? || ps.destroying_set?
    end

    ps ||= Prog::Vnet::SubnetNexus.assemble(
      Config.github_runner_service_project_id,
      location_id:,
      allow_only_ssh: true,
      ipv4_range_size: 28,
    ).subject

    vm_st = Prog::Vm::Nexus.assemble_with_sshable(
      Config.github_runner_service_project_id,
      unix_user: "runneradmin",
      sshable_unix_user: "runneradmin",
      name: github_runner.ubid.to_s,
      size:,
      location_id:,
      boot_image:,
      storage_volumes: [{size_gib: label_data["storage_size_gib"], encrypted: true, track_written: false}],
      enable_ip4: true,
      arch:,
      swap_size_bytes: 4294963200, # ~4096MB, the same value with GitHub hosted runners
      private_subnet_id: ps.id,
      alternative_families:,
      nested_virtualization:,
      use_eip: false,
      waiting_strand_id: strand.id,
      allocated_waiting_strand_id: strand.id,
      ch_version:,
      runner_metrics:,
    )

    vm_st.subject
  end

  def installation_private_subnet(location_id)
    installation.private_subnets_dataset.first(Sequel[:github_installation_private_subnet][:location_id] => location_id)
  end

  def update_billing_record
    # If the runner is destroyed before it's ready or doesn't pick a job, don't charge for it.
    return unless github_runner.ready_at && github_runner.has_workflow_job_info?

    alien = !vm.location.metal?
    billed_vm_size = if installation.free_runner_upgrade?(github_runner.created_at)
      # If we enable free upgrades for the project, we should charge
      # the customer for the label's VM size instead of the effective VM size.
      label_data["vm_size"]
    elsif alien
      # Alien runners are billed by the label's vCPU count, not the instance's;
      # 30 vCPU labels run on 32 vCPU instances but are still billed for 30.
      "#{%w[m8a m7a].include?(vm.family) ? "premium" : "standard"}-#{label_data["vcpus"]}"
    else
      "#{vm.family}-#{vm.vcpus}"
    end
    billed_vm_size += "-arm" if arch == "arm64"
    now = Time.now
    github_runner.update(billed_vm_size:, completed_at: now)
    rate_id = BillingRate.from_resource_properties("GitHubRunnerMinutes", billed_vm_size, "global")["id"]

    resource_id, resource_label = if project.get_ff_github_billing_by_repository
      [github_runner.repository_id, github_runner.repository_name]
    else
      [installation.id, installation.name]
    end

    billed_from = github_runner.ready_at
    if (started_at = github_runner.job_started_at)
      observe_duration("pickup", [started_at - billed_from, 0].max)
      observe_duration("wait", started_at - github_runner.created_at)
      billed_from = [billed_from, started_at].max
    end

    duration = Time.now - billed_from
    used_amount = (duration / 60).ceil
    observe_duration("job", duration)
    github_runner.log_duration("runner_completed", duration)

    alien_minutes_key = "#{vm.location.provider}_#{runner_family}_minutes"
    retries = 0
    begin
      begin_time = now.to_date.to_time
      end_time = begin_time + 24 * 60 * 60
      today_record = BillingRecord
        .where(project_id: project.id, resource_id:, billing_rate_id: rate_id)
        .where { Sequel.pg_range(it.span).overlaps(Sequel.pg_range(begin_time...end_time)) }
        .first

      if today_record
        today_record.amount = Sequel[:amount] + used_amount
        if alien
          tags = Sequel.pg_jsonb_op(:resource_tags)
          alien_minutes = Sequel.function(:coalesce, tags.get_text(alien_minutes_key).cast(:integer), 0) + used_amount
          today_record.resource_tags = tags.set([alien_minutes_key], Sequel.function(:to_jsonb, alien_minutes))
        end
        today_record.save_changes(validate: false)
      else
        BillingRecord.create(
          project_id: project.id,
          resource_id:,
          resource_name: "Daily Usage #{begin_time.strftime("%Y-%m-%d")} (#{resource_label})",
          billing_rate_id: rate_id,
          span: Sequel.pg_range(begin_time...end_time),
          amount: used_amount,
          resource_tags: alien ? {alien_minutes_key => used_amount} : {},
        )
      end
    rescue Sequel::Postgres::ExclusionConstraintViolation
      # The billing record has an exclusion constraint, which prevents the
      # creation of multiple billing records for the same day. If a thread
      # encounters this constraint, it immediately retries 4 times.
      retries += 1
      retry unless retries > 4
      raise
    end
  end

  def observe_duration(stage, duration)
    github_runner.observe_duration(stage, duration, concurrency_limited: !!concurrency_limited)
  end

  def log_registered
    registration = github_runner.ready_at - github_runner.allocated_at
    observe_duration("registration", registration)
    github_runner.log_duration("runner_registered", registration)
  end

  def client
    @client ||= installation.client(auto_paginate: true)
  end

  def busy?
    return unless github_runner.runner_id
    rescue_common_github_api_errors do
      client.get(runners_path(github_runner.runner_id))[:busy]
    end
  rescue Octokit::NotFound
    nil
  end

  def rescue_common_github_api_errors
    yield
  rescue Octokit::InstallationSuspended
    # The customer suspended the Ubicloud GitHub App installation, so no
    # installation access token can be created and every API call will fail
    # until they unsuspend it. Deregistration is impossible; clean up our
    # side without talking to the GitHub API.
    installation_ubid = github_runner.installation.ubid
    Clog.emit("GitHub installation is suspended", {github_installation_suspended: {installation_ubid:, label: github_runner.label, repository_name: github_runner.repository_name}})
    start_transaction_if_needed do
      github_runner.incr_skip_deregistration
      github_runner.incr_destroy unless destroying_set?
      nap 0
    end
  rescue Octokit::Error => e
    installation_ubid = github_runner.installation.ubid
    page_args, email_body = case e.message
    when /Repository level self-hosted runners are disabled/
      [
        ["Repository level self-hosted runners are disabled on #{installation_ubid}", ["GithubSelfHostRunnersDisabled", installation_ubid], github_runner.installation_id],
        [
          "\"Repository level self-hosted runners are disabled on this repository.\"",
          "To use Ubicloud runners, you need to enable self-hosted runners for this repository in your GitHub organization settings.",
        ],
      ]
    when /GitHub Actions is disabled on this repository/
      [
        ["GitHub Actions is disabled on #{installation_ubid}", ["GithubActionsDisabled", installation_ubid], github_runner.installation_id],
        [
          "\"GitHub Actions is disabled on this repository.\"",
          "To use Ubicloud runners, you need to enable GitHub Actions for this repository in your GitHub organization settings.",
        ],
      ]
    when /your IP address is not permitted to access this resource/
      [
        ["The organization has an IP allow list enabled on #{installation_ubid}", ["GithubIPAllowlistEnabled", installation_ubid], github_runner.installation_id],
        [
          "\"Although you appear to have the correct authorization credentials, your organization has an IP allow list enabled, and our control plane's IP address is not permitted to access this resource.\"",
          "To use Ubicloud runners, you need to disable the IP allow list in your GitHub organization settings.",
        ],
      ]
    when /Resource not accessible by integration/
      repository_ubid = github_runner.repository.ubid
      [
        ["Repository #{repository_ubid} not accessible by integration on #{installation_ubid}", ["GithubResourceNotAccessible", installation_ubid, repository_ubid], github_runner.repository_id],
        [
          "\"Resource not accessible by integration.\"",
          "This usually means this repository isn't included in the Ubicloud GitHub App's repository access. To use Ubicloud runners, you need to add this repository to the Ubicloud GitHub App's allowed repository list in your GitHub settings.",
        ],
      ]
    end

    if page_args
      Clog.emit("Matched a known GitHub API error", {matched_github_api_error: {error_message: e.message, label: github_runner.label, repository_name: github_runner.repository_name}})
      summary, tag_parts, resource_id = page_args
      # Only notify when a new page is created, to avoid duplicate emails.
      start_transaction_if_needed do
        page = Prog::PageNexus.assemble(summary, tag_parts, installation_ubid, resource_id:, severity: "info")
        if page && (receivers = Authorization.allowed_accounts_dataset(project.id, "Project:github", project).select_map(:email)).any?
          repository_name = github_runner.repository_name
          Util.send_email(
            receivers,
            "Action Required: Couldn't provision Ubicloud runners for the \"#{repository_name}\" repository",
            greeting: "Hello,",
            body: [
              "Our monitoring system detected that we can't provision Ubicloud runners for your \"#{repository_name}\" repository due to the following error:",
              *email_body,
              "Please don't hesitate to reach out at support@ubicloud.com if you have any questions or need any help.",
            ],
          )
        end
        github_runner.incr_destroy
        nap 0
      end
    end

    if e.message.match?(/has reached max limit of \d+ runners/)
      # GitHub rejects new registrations once the runner group holds
      # 10,000 runners. While clover's just-in-time runners are
      # deregistered on job completion and reaped by GitHub within a
      # day otherwise, some repositories have multiple sources of
      # runners registered, and some of those may be non-ephemeral and
      # subject to resource leaks; GitHub reaps such leaked runners
      # only after fourteen days. It is this case that compels
      # ignoring this kind of exception, rather than assuming clover
      # caused it.
      Clog.emit("The runner group is full", {runner_group_full: {label: github_runner.label, repository_name: github_runner.repository_name}})
      github_runner.incr_destroy
      nap 0
    end

    if e.message.include?("API rate limit exceeded")
      rate_limit = client.rate_limit
      start_transaction_if_needed do
        Prog::PageNexus.assemble(
          "GitHub API rate limit exceeded for installation #{installation_ubid}",
          ["GithubRateLimitExceeded", installation_ubid],
          installation_ubid,
          resource_id: github_runner.installation_id,
          severity: "info",
          extra_data: {
            remaining: rate_limit.remaining,
            limit: rate_limit.limit,
            resets_at: rate_limit.resets_at,
          },
        )
        remaining_seconds = rate_limit.resets_at - Time.now
        if destroying_set?
          register_deadline(nil, 15 * 60, allow_extension: true, message: "finish destroying after GitHub API rate limit")
          if remaining_seconds >= 15 * 60
            github_runner.incr_skip_deregistration
            nap 0
          end
        else
          register_deadline("wait", 10 * 60, allow_extension: true, message: "recover from GitHub API rate limit")
          if remaining_seconds >= 10 * 60
            github_runner.incr_destroy
            nap 0
          end
        end
        nap [remaining_seconds, 30].max
      end
    end

    # The rate limit endpoint doesn't report the secondary rate limit.
    if e.response_status == 429 || e.message.include?("exceeded a secondary rate limit")
      retry_after = (e.response_headers["retry-after"] || 60).to_i
      Clog.emit("GitHub secondary rate limit exceeded", {github_secondary_rate_limit_exceeded: {installation_ubid:, label: github_runner.label, repository_name: github_runner.repository_name, retry_after:}})
      if destroying_set?
        register_deadline(nil, 15 * 60, allow_extension: 60 * 60, message: "finish destroying after GitHub secondary rate limit")
      else
        register_deadline("wait", 10 * 60, allow_extension: 60 * 60, message: "recover from GitHub secondary rate limit")
      end
      nap(retry_after + rand(30))
    end

    raise
  end

  def arch
    label_data["arch"]
  end

  def x64?
    arch == "x64"
  end

  def runner_family
    (x64? && installation.premium_runner_enabled?) ? "premium" : label_data["family"]
  end

  def runners_path(suffix = nil)
    "/repos/#{github_runner.repository_name}/actions/runners#{"/#{suffix}" if suffix}"
  end

  def support_alien?
    label_data["vcpus"] <= 30
  end

  def alien_allowed?
    !installation.us_only? && !project.get_ff_no_alien_runners && !listed_repository?(project.get_ff_no_alien_runner_repositories)
  end

  def listed_repository?(repository_names)
    repository_names&.any? { it.casecmp?(github_runner.repository_name) }
  end

  def before_destroy
    register_deadline(nil, 15 * 60, message: "finish destroying")
    update_billing_record
  end

  # The wait label polls the runner over SSH and the GitHub API. Running it
  # outside a transaction keeps a database connection from staying open
  # during that I/O.
  def transaction_around_run?
    case strand.label
    when "start", "wait_concurrency_limit", "apply_custom_label_quota", "wait_allocation_slot", "allocate_vm", "wait_vm", "setup_environment", "register_runner", "wait", "destroy", "wait_vm_destroy"
      false
    else
      true
    end
  end

  label def start
    unless project.active?
      start_transaction do
        github_runner.destroy
        pop "Could not provision a runner for inactive project"
      end
    end
    hop_wait_concurrency_limit unless quota_available?
    hop_apply_custom_label_quota if github_runner.custom_label
    hop_wait_allocation_slot
  end

  def quota_available?
    # In existing Github quota calculations, we compare total allocated cpu count
    # with the cpu limit and allow passing the limit once. This is because we
    # check quota and allocate VMs in different labels hence transactions and it
    # is difficult to enforce quotas in the environment with lots of concurrent
    # requests. There are some remedies, but it would require some refactoring
    # that I'm not keen to do at the moment. Although it looks weird, passing 0
    # as requested_additional_usage keeps the existing behavior. Hard limited
    # projects pass the runner's vCPUs, so their last runner stays within the limit.
    resource_type = x64? ? "GithubRunnerVCpu" : "GithubRunnerVCpuArm"
    project.quota_available?(resource_type, requested_quota_vcpus)
  end

  def aws_quota_available?
    resource_type = x64? ? "GithubRunnerVCpuAws" : "GithubRunnerVCpuArmAws"
    project.quota_available?(resource_type, requested_quota_vcpus)
  end

  def requested_quota_vcpus
    project.get_ff_hard_runner_concurrency_limit ? label_data["vcpus"] : 0
  end

  # A runner bound for an alien cloud goes to GCP instead of AWS with the
  # project's ratio as its chance. Runners that need KVM stay on AWS.
  def draw_gcp_spill?
    (ratio = project.get_ff_gcp_alien_runners_ratio) &&
      x64? &&
      [8, 16, 30].include?(label_data["vcpus"]) &&
      !listed_repository?(project.get_ff_kvm_alien_runner_repositories) &&
      Config.github_runner_gcp_location_id &&
      Config.github_runner_gcp_private_subnet_id &&
      rand < ratio
  end

  def aws_spill_capacity_available?
    aws_spill_vpc_available? && GithubRunner.aws_vm_usage.first < Config.github_runner_aws_spill_vcpu_capacity
  end

  # Runners of an installation share one AWS VPC, so only the installations
  # without one need a new VPC.
  def aws_spill_vpc_available?
    location_id = Config.github_runner_aws_location_id
    installation_private_subnet(location_id) ||
      DB[:github_installation_private_subnet].where(location_id:).count < Config.github_runner_aws_spill_installation_capacity
  end

  # If the metal allocator has no host for the VM 45 seconds after it was
  # created, start the runner on AWS instead of letting the job wait longer.
  def spill_unallocated_vm?
    vm.location_id == Location::GITHUB_RUNNERS_ID &&
      !vm.allocated_at &&
      Time.now - vm.created_at > 45 &&
      support_alien? &&
      vm.waiting_for_capacity_set? &&
      alien_allowed? &&
      aws_quota_available? &&
      aws_spill_capacity_available?
  end

  def destroy_vm
    subnets_ds = vm.private_subnets_dataset
      .exclude(Sequel[:private_subnet][:id] => installation.private_subnets_dataset.select(:id))
      .exclude(Sequel[:private_subnet][:name] => PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME, Sequel[:private_subnet][:project_id] => Config.github_runner_service_project_id)
    subnets_ds.all do |subnet|
      subnet.firewalls_dataset.destroy
    end
    PrivateSubnet.incr_destroy(subnets_ds.select(Sequel[:private_subnet][:id]))
    vm.incr_destroy
  end

  label def wait_concurrency_limit
    # An operator can set the spill over semaphore by hand to override the checks below.
    hop_allocate_vm if spill_over_set? && alien_allowed?

    if quota_available?
      hop_apply_custom_label_quota if github_runner.custom_label
      hop_wait_allocation_slot
    end

    self.concurrency_limited = true unless concurrency_limited

    if project.reputation == "limited"
      ControlPlaneMetrics.count_runner_admission(decision: "limited_reputation")
      Clog.emit("not allowed because of limited reputation", {limited_reputation: {label: github_runner.label, repository_name: github_runner.repository_name}})
      nap rand(30..90)
    end

    if project.get_ff_hard_runner_concurrency_limit
      ControlPlaneMetrics.count_runner_admission(decision: "hard_concurrency_limit")
      Clog.emit("not allowed because of hard concurrency limit", {hard_concurrency_limit: {label: github_runner.label, repository_name: github_runner.repository_name}})
      nap rand(30..90)
    end

    # check utilization, if it's high, wait for it to go down. Some hosts run
    # out of hugepages before cores, so use the more utilized resource.
    location_filter = installation.allocator_preferences["location_filter"] || [Location::GITHUB_RUNNERS_ID]
    family_utilization = VmHost.where(allocation_state: "accepting", location_id: location_filter, arch:)
      .where { (total_cores > 0) & (total_hugepages_1g > 0) }
      .select_group(:family)
      .select_append {
        round(greatest(
          sum(:used_cores) * 100.0 / sum(:total_cores),
          sum(:used_hugepages_1g) * 100.0 / sum(:total_hugepages_1g),
        ), 2).cast(:float).as(:utilization)
      }
      .to_hash(:family, :utilization)

    std_util = family_utilization.fetch("standard", 100)
    prem_util = family_utilization.fetch("premium", 100)

    is_high_util = if x64? && label_data["family"] == "standard" && installation.premium_runner_enabled?
      prem_util > 90 && std_util > 90
    else
      family_utilization.fetch(label_data["family"], 0) > 90
    end

    if is_high_util
      can_spill_over = support_alien? && alien_allowed? && project.get_ff_spill_to_alien_runners
      seconds_until_spill = Config.github_runner_aws_spill_threshold_seconds - (Time.now - github_runner.created_at)

      if can_spill_over && seconds_until_spill <= 0 && aws_quota_available?
        unless aws_spill_capacity_available?
          ControlPlaneMetrics.count_runner_admission(decision: "spill_capacity_exceeded")
          Clog.emit("not allowed because of high utilization and spill capacity exceeded", {exceeded_spill_capacity: {family_utilization:, label: github_runner.label, arch:, repository_name: github_runner.repository_name}})
          nap rand(30..90)
        end

        ControlPlaneMetrics.count_runner_admission(decision: "spilled_over")
        Clog.emit("spilled over runner", {spilled_over_runner: {family_utilization:, label: github_runner.label, arch:, repository_name: github_runner.repository_name}})
        start_transaction do
          github_runner.incr_spill_over
          hop_allocate_vm
        end
      end

      ControlPlaneMetrics.count_runner_admission(decision: "high_utilization")
      Clog.emit("not allowed because of high utilization", {reached_concurrency_limit: {family_utilization:, label: github_runner.label, arch:, repository_name: github_runner.repository_name}})

      nap_seconds = rand(30..90)
      # Don't sleep past the moment when the runner is old enough to spill over.
      nap_seconds = [nap_seconds, seconds_until_spill.ceil].min if can_spill_over && seconds_until_spill > 0
      nap nap_seconds
    end

    ControlPlaneMetrics.count_runner_admission(decision: "low_utilization")
    Clog.emit("allowed because of low utilization", {exceeded_concurrency_limit: {family_utilization:, label: github_runner.label, repository_name: github_runner.repository_name}})

    if x64? && ((prem_util > 90) || (installation.free_runner_upgrade? && prem_util > 50))
      start_transaction do
        github_runner.incr_not_upgrade_premium
        concurrency_available_hop
      end
    end

    concurrency_available_hop
  end

  def concurrency_available_hop
    hop_apply_custom_label_quota if github_runner.custom_label
    hop_wait_allocation_slot
  end

  label def apply_custom_label_quota
    custom_label = github_runner.custom_label
    hop_wait_allocation_slot unless custom_label.concurrent_runner_count_limit

    new_allocated_runner_count = Sequel[:allocated_runner_count] + 1
    start_transaction do
      updated_rows = GithubCustomLabel
        .where(name: github_runner.actual_label, installation_id: github_runner.installation_id)
        .where(new_allocated_runner_count <= Sequel[:concurrent_runner_count_limit])
        .update(allocated_runner_count: new_allocated_runner_count)

      if updated_rows != 1
        Clog.emit("hit custom label concurrency limit", {custom_label_concurrency_limit: {actual_label: github_runner.actual_label, label: github_runner.label, installation_id: github_runner.installation_id, repository_name: github_runner.repository_name}})
        nap rand(5..15)
      end
      hop_wait_allocation_slot
    end
  end

  label def wait_allocation_slot
    slots = Config.github_runner_allocation_slots
    hop_allocate_vm if slots == 0

    waited = Time.now - github_runner.created_at
    usable_slots = slots * (0.5 + 0.5 * [waited / 3600, 1].min)
    hop_allocate_vm if Vm.where(location_id: Location::GITHUB_RUNNERS_ID, arch:, vm_host_id: nil).count < usable_slots

    nap rand(20..40)
  end

  label def allocate_vm
    start_transaction do
      if project.cutoff?
        github_runner.incr_destroy
        nap 0
      end

      picked_vm = pick_vm
      github_runner.update(vm_id: picked_vm.id, location_id: picked_vm.location_id, allocated_at: Time.now)
      picked_vm.update(name: github_runner.ubid.to_s)
      github_runner.reload
      allocation = github_runner.allocated_at - github_runner.created_at
      observe_duration("allocation", allocation)
      github_runner.log_duration("runner_allocated", allocation)

      hop_wait_vm
    end
  end

  label def wait_vm
    if spill_unallocated_vm?
      Clog.emit("spilled over unallocated runner", {spilled_over_unallocated_runner: {label: github_runner.label, arch:, repository_name: github_runner.repository_name}})
      start_transaction do
        destroy_vm
        github_runner.update(vm_id: nil, location_id: nil, allocated_at: nil)
        github_runner.incr_spill_over
        hop_allocate_vm
      end
    end

    if project.get_ff_early_jit_registration && vm.allocated_at && !github_runner.encoded_jit_config
      generate_jit_config
    end

    # The vm prog schedules this strand when the vm is allocated to a host,
    # which lets that run generate the jit config while the vm boots, and
    # again when the vm is ready, so the nap is only a fallback for signals
    # we never receive.
    unless vm.provisioned_at
      if vm.vm_host && !boot_bug_checked && Time.now > vm.allocated_at + 5 * 60
        self.boot_bug_checked = true
        # Note that if the runner is replaced, the generated jit_config will
        # not be saved for it, but that shouldn't be matter as replacing the
        # runner results in the runner being destroyed anyway.
        replace_runner_on_known_kernel_boot_bug
      end
      nap 10
    end

    register_deadline("wait", 10 * 60, message: "finish setup")
    start_transaction do
      # This saves the changes made by generate_jit_config
      github_runner.save_changes
      hop_setup_environment
    end
  end

  def setup_info
    vmh = vm.vm_host
    {
      group: "Ubicloud Managed Runner",
      detail: {
        "Name" => github_runner.ubid,
        "Label" => github_runner.label,
        "VM Family" => vm.family,
        "Arch" => vm.arch,
        "Image" => vm.boot_image,
        "VM Host" => vmh&.ubid,
        "VM Pool" => vm.pool_id ? UBID.to_ubid(vm.pool_id) : nil,
        "Location" => vmh&.location&.name,
        "Datacenter" => vmh&.data_center,
        "Project" => project.ubid,
        "Console URL" => "#{Config.base_url}#{project.path}/github",
      }.map { "#{_1}: #{_2}" }.join("\n"),
    }
  end

  label def setup_environment
    command = [NetSsh.command(<<~COMMAND, setup_info: setup_info.to_json, runtime_token: vm.runtime_token, base_url: Config.base_url)]
      # To make sure the script errors out if any command fails
      set -ueo pipefail
      # The `imagedata.json` file contains information about the generated image.
      # I enrich it with details about the Ubicloud environment and placed it in the runner's home directory.
      # GitHub-hosted runners also use this file as setup_info to show on the GitHub UI.
      jq '. += [':setup_info']' /imagegeneration/imagedata.json | sudo -u runner tee /home/runner/actions-runner/.setup_info > /dev/null

      # We use a JWT token to authenticate the virtual machines with our runtime API. This token is valid as long as the vm is running.
      # ubicloud/cache package which forked from the official actions/cache package, sends requests to UBICLOUD_CACHE_URL using this token.
      echo "UBICLOUD_RUNTIME_TOKEN=":runtime_token"
      UBICLOUD_CACHE_URL=":base_url"/runtime/github/" | sudo tee -a /etc/environment > /dev/null
    COMMAND

    private_ipv4 = vm.private_ipv4
    command << if installation.cache_enabled
      NetSsh.command(<<~COMMAND, private_ipv4:)
        echo "CUSTOM_ACTIONS_CACHE_URL=http://":private_ipv4":51123/random_token/" | sudo tee -a /etc/environment > /dev/null
      COMMAND
    else
      NetSsh.command(<<~COMMAND)
        echo "ACTIONS_CACHE_SERVICE_V2=true" | sudo tee -a /etc/environment > /dev/null
      COMMAND
    end

    unless vm.location.metal?
      command << NetSsh.command(<<~COMMAND, private_ipv4:)
        echo :private_ipv4" ubicloudhostplaceholder.blob.core.windows.net" | sudo tee -a /etc/hosts > /dev/null
      COMMAND
    end

    if project.get_ff_github_runner_metrics
      command << GithubRunnerMetrics.install_command(metal: vm.location.metal?)
    end

    if (cache_proxy_url = project.get_ff_cache_proxy_download_url&.dig(label_data["arch"]))
      command << NetSsh.command(<<~COMMAND, cache_proxy_url:)
        sudo systemctl stop cache-proxy.service
        curl --globoff --disallow-username-in-url -fsSL -o /tmp/cache-proxy.tar.gz :cache_proxy_url
        sudo tar xzf /tmp/cache-proxy.tar.gz -C /usr/local/share/cache-proxy
        sudo systemctl start cache-proxy.service
      COMMAND
    end

    # Remove comments and empty lines before sending them to the machine
    begin
      vm.sshable.cmd("bash", stdin: NetSsh.combine(*command, joiner: "").gsub(/^(\s*# .*)?\n/, ""), log: :on_error)
    rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH
      replace_runner_on_known_kernel_boot_bug
      raise
    end
    github_runner.encoded_jit_config ? hop_start_runner : hop_register_runner
  end

  def known_kernel_boot_bug?
    return false unless (host = vm.vm_host)

    host.sshable.cmd("sudo grep -qszE :re /vm/:name/serial.log && echo match || true", re: KNOWN_KERNEL_BOOT_BUG_SIGNATURES.join("|"), name: vm.inhost_name).include?("match")
  end

  def replace_runner_on_known_kernel_boot_bug
    return unless known_kernel_boot_bug?

    Clog.emit("replacing runner vm on known kernel boot bug", {known_kernel_boot_bug: {github_runner_ubid: github_runner.ubid, repository_name: github_runner.repository_name, vm_ubid: vm.ubid}})
    start_transaction do
      github_runner.provision_spare_runner
      github_runner.incr_destroy
      nap 0
    end
  end

  # The old route, taken when the jit config was not generated at wait_vm
  # because the early_jit_registration feature flag is not enabled for the
  # project. Remove it together with the flag once the rollout completes.
  label def register_runner
    # We use generate-jitconfig instead of registration-token because it's
    # recommended by GitHub for security reasons.
    # https://docs.github.com/en/actions/security-guides/security-hardening-for-github-actions#using-just-in-time-runners
    data = {name: github_runner.ubid.to_s, labels: [github_runner.actual_label || github_runner.label], runner_group_id: 1, work_folder: "/home/runner/work"}
    response = rescue_common_github_api_errors do
      client.post(runners_path("generate-jitconfig"), data)
    end
    vm.sshable.cmd(<<~COMMAND, stdin: response[:encoded_jit_config], log: :on_error)
    sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
    sudo systemctl start runner-script.service
    COMMAND
    log_registered

    start_transaction do
      github_runner.update(runner_id: response[:runner][:id], ready_at: Time.now)
      hop_wait
    end
  rescue Octokit::Conflict => e
    raise unless e.message.include?("Already exists")

    # If the runner already exists at GitHub side, this suggests that the
    # process terminated prematurely before hop wait. We can't be sure if the
    # script was started or not without checking the runner status. We need to
    # locate the runner using the name and decide delete or continue to wait.
    runners = rescue_common_github_api_errors do
      client.paginate(runners_path) do |data, last_response|
        data[:runners].concat last_response.data[:runners]
      end
    end
    unless (runner = runners[:runners].find { it[:name] == github_runner.ubid.to_s })
      fail "BUG: Failed with runner already exists error but couldn't find it"
    end

    runner_id = runner.fetch(:id)
    # If the runner script is not started yet, we can delete the runner and
    # register it again.
    if vm.sshable.cmd(RUNNER_SCRIPT_SUBSTATE_COMMAND).chomp == "dead"
      Clog.emit("Deregistering runner because it already exists", [github_runner, {existing_runner: {runner_id:}}])
      rescue_common_github_api_errors do
        client.delete(runners_path(runner_id))
      end
      nap 5
    end

    # The runner script is already started. We persist the runner_id and allow
    # wait label to decide the next step.
    Clog.emit("The runner already exists but the runner script is started too", [github_runner, {existing_runner: {runner_id:}}])
    start_transaction do
      github_runner.update(runner_id:, ready_at: Time.now)
      hop_wait
    end
  rescue Octokit::NotFound
    Clog.emit("Repository not found", {repository_not_found: {installation_ubid: github_runner.installation.ubid, label: github_runner.label, repository_name: github_runner.repository_name}})
    start_transaction do
      github_runner.incr_destroy
      nap 0
    end
  end

  def generate_jit_config(regenerate: false)
    if regenerate
      begin
        rescue_common_github_api_errors do
          client.delete(runners_path(github_runner.runner_id))
        end
      rescue Octokit::NotFound
        nil
      end
      github_runner.encoded_jit_config = github_runner.runner_id = nil
    end

    # We use generate-jitconfig instead of registration-token because it's
    # recommended by GitHub for security reasons.
    # https://docs.github.com/en/actions/security-guides/security-hardening-for-github-actions#using-just-in-time-runners
    data = {name: github_runner.ubid.to_s, labels: [github_runner.actual_label || github_runner.label], runner_group_id: 1, work_folder: "/home/runner/work"}
    response = rescue_common_github_api_errors do
      client.post(runners_path("generate-jitconfig"), data)
    end
    github_runner.runner_id = response[:runner][:id]
    github_runner.encoded_jit_config = response[:encoded_jit_config]
  rescue Octokit::Conflict => e
    raise unless e.message.include?("Already exists")

    # A previous generation registered the runner, but the process terminated
    # before persisting the config. The config is unrecoverable, and the
    # runner script cannot have been started without it, so deregister the
    # runner and generate a new config on the next run.
    runners = rescue_common_github_api_errors do
      client.paginate(runners_path) do |data, last_response|
        data[:runners].concat last_response.data[:runners]
      end
    end
    unless (runner = runners[:runners].find { it[:name] == github_runner.ubid.to_s })
      fail "BUG: Failed with runner already exists error but couldn't find it"
    end
    Clog.emit("Deregistering runner because it already exists", [github_runner, {existing_runner: {runner_id: runner.fetch(:id)}}])
    rescue_common_github_api_errors do
      client.delete(runners_path(runner.fetch(:id)))
    end
    nap 5
  end

  label def start_runner
    hop_register_runner unless (encoded_jit_config = github_runner.encoded_jit_config)

    # GitHub expires unused JIT configs about an hour after generation, which
    # happens within a tick of the later of these two times. Deliver a
    # freshly generated config if it may have expired.
    if Time.now > [github_runner.allocated_at, vm.allocated_at].max + 15 * 60
      Clog.emit("Regenerating possibly expired JIT config", [github_runner, {expired_jit_config: {runner_id: github_runner.runner_id}}])
      encoded_jit_config = generate_jit_config(regenerate: true)
    end

    vm.sshable.cmd(<<~COMMAND, stdin: encoded_jit_config, log: :on_error)
    sudo -u runner tee /home/runner/actions-runner/.jit_token > /dev/null
    sudo systemctl start runner-script.service
    COMMAND
    github_runner.update(ready_at: Time.now, encoded_jit_config: nil)
    log_registered

    hop_wait
  end

  label def wait
    register_deadline(nil, 5 * 24 * 60 * 60, message: "finish running job")
    substate = begin
      vm.sshable.cmd(RUNNER_SCRIPT_SUBSTATE_COMMAND).chomp
    rescue *Sshable::SSH_CONNECTION_ERRORS
      if vm.location.aws? && vm.aws_instance
        instance_id = vm.aws_instance.instance_id
        instance_response = vm.location.location_credential_aws.client.describe_instances({filters: [{name: "instance-id", values: [instance_id]}, {name: "tag:Ubicloud", values: [Config.provider_resource_tag_value]}]}).reservations.first&.instances&.first
        if instance_response && instance_response.dig(:state, :name) == "terminated" && instance_response.dig(:state_reason, :code) == "Server.SpotInstanceTermination"
          Clog.emit("Spot instance interrupted", [github_runner, {interrupted_runner: {instance_id:}}])
          allow_database_modifications!
          github_runner.incr_destroy
          nap 0
        end
      end
      check_workflow_job
      raise
    end

    case substate
    when "exited"
      allow_database_modifications!
      github_runner.incr_destroy
      nap 15
    when "failed"
      Clog.emit("The runner script failed", github_runner)
      start_transaction do
        github_runner.provision_spare_runner
        github_runner.incr_destroy
        nap 0
      end
    end

    check_workflow_job
    nap(github_runner.has_workflow_job_info? ? 5 * 60 : 60)
  end

  def check_workflow_job
    # JIT tokens are valid for 5 minutes. If the runner doesn't pick a job
    # within that time, the job may have been cancelled prior to assignment,
    # so we destroy the runner. We check if the runner is busy or not with
    # GitHub API, but sometimes GitHub assigns a job at the last second.
    # Therefore, we wait a few extra seconds beyond the 5 minute mark.
    if !github_runner.has_workflow_job_info? && Time.now > github_runner.ready_at + 5 * 60 + 10 && !busy?
      register_deadline(nil, 2 * 60 * 60, message: "finish destroying after not picking a job")
      Clog.emit("The runner did not pick a job", github_runner)
      allow_database_modifications!
      github_runner.incr_destroy
      nap 0
    end
  end

  def collect_final_telemetry
    vm_host = vm.vm_host
    # If the runner is not assigned any job or job is not successful, we log
    # journalctl output to debug if there was any problem with the runner script.
    case (conclusion = github_runner.conclusion)
    when "success"
      nil
    else
      if vm_host
        serial_log_path = "/vm/#{vm.inhost_name}/serial.log"
        vm.vm_host.sshable.cmd("sudo ln :serial_log_path /var/log/ubicloud/serials/:ubid\\_serial.log", serial_log_path:, ubid: github_runner.ubid, log: :on_error)
      end
      # We grep only the lines related to 'run-withenv' and 'systemd'. Other
      # logs include outputs from subprocesses like php, sudo, etc., which
      # could contain sensitive data. 'run-withenv' is the main process,
      # while systemd lines provide valuable insights into the lifecycle of
      # the runner script, including OOM issues.
      # We exclude the 'Started' line to avoid exposing the JIT token.
      vm.sshable.cmd("journalctl -u runner-script -t 'run-withenv.sh' -t 'systemd' --no-pager | grep -Fv Started")
    end

    # We log the remaining limit DockerHub rate limit to analyze it
    docker_quota_limit_command = <<~COMMAND
      TOKEN=$(curl -m 10 -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
      curl -m 10 -s --head -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep ratelimit
    COMMAND
    quota_output = vm.sshable.cmd(docker_quota_limit_command, log: false).to_s
    if (/^ratelimit-limit:\s*(?<limit>\d+);w=(?<limit_window>\d+)/ =~ quota_output) &&
        (/^ratelimit-remaining:\s*(?<remaining>\d+);w=(?<remaining_window>\d+)/ =~ quota_output)
      dockerhub_rate_limits = {
        limit: limit.to_i,
        limit_window: limit_window.to_i,
        remaining: remaining.to_i,
        remaining_window: remaining_window.to_i,
        source: quota_output[/^docker-ratelimit-source:\s*(\S+)/, 1],
      }
      Clog.emit("Remaining DockerHub rate limits", {dockerhub_rate_limits:})
    end

    if (cache_proxy_log = vm.sshable.cmd(%q(sudo test -f /var/log/cacheproxy.log && sudo grep -vE -e '"level":"INFO"' -e '"error_type":"backend".*"status_code":(204|409)[,}]' /var/log/cacheproxy.log | tail -n 200), log: false))
      cache_proxy_log.each_line do |line|
        line.strip!
        next if line.empty?
        message = begin
          JSON.parse(line)
        rescue JSON::ParserError
          line
        end
        Clog.emit("Cache proxy error", {cache_proxy_error: {message:, label: github_runner.label, repository_name: github_runner.repository_name, conclusion:, vm_host_ubid: vm_host&.ubid, data_center: vm_host&.data_center}})
      end
    end
  rescue Net::SSH::AuthenticationFailed, *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError
    Clog.emit("Failed to collect final telemetry", github_runner)
  end

  label def destroy
    # If the runner is still running a job and mistakenly hopped to destroy due
    # to stale data, we check with the GitHub API to verify if it's busy or not.
    # This prevents the underlying VM from being destroyed and the job from failing.
    # If the workflow job status is completed, we can safely destroy it,
    # since we have the latest data and GitHub deregisters ephemeral runners
    # when the job is completed. In certain situations, such as fraudulent activity,
    # we may need to bypass this verification and immediately remove the runner
    # using the semaphore.
    unless github_runner.skip_deregistration_set? || github_runner.status == "completed"
      case busy?
      when true
        Clog.emit("The runner is still running a job", github_runner)
        register_deadline(nil, 15 * 60, allow_extension: true, message: "finish destroying while running a job")
        register_deadline("wait_vm_destroy", 2 * 60 * 60, message: "finish running job before destroying")
        start_transaction do
          decr_destroy
          nap 15
        end
      when false
        rescue_common_github_api_errors do
          client.delete(runners_path(github_runner.runner_id))
        end
        start_transaction do
          decr_destroy
          nap 5
        end
      end
    end

    collect_final_telemetry if vm&.allocated_at

    start_transaction do
      decr_destroy

      if vm
        self.vm_family = vm.family
        destroy_vm
      end

      if github_runner.custom_label
        new_runner_count = Sequel[:allocated_runner_count] - 1
        updated_rows = GithubCustomLabel
          .where(name: github_runner.actual_label, installation_id: github_runner.installation_id)
          .where(new_runner_count >= 0)
          .update(allocated_runner_count: new_runner_count)

        if updated_rows != 1
          Clog.emit("failed to decrement custom label allocated runner count", {failed_decrement_custom_label_allocated_runner_count: {actual_label: github_runner.actual_label, label: github_runner.label, installation_id: github_runner.installation_id, repository_name: github_runner.repository_name}})
        end
      end
      hop_wait_vm_destroy
    end
  end

  label def wait_vm_destroy
    unless vm.nil?
      # The VM strand has its own destroy deadline, so a stuck VM pages.
      # AWS runners are paged by Vm::Aws::TerminateInstances instead.
      register_deadline(nil, 15 * 60, allow_extension: true, message: "finish destroying")
      nap 10
    end

    if github_runner.job_id && github_runner.runner_id && github_runner.run_id && github_runner.completed_at
      unless (workflow_run_create_date = github_runner.workflow_run_create_date)
        begin
          run = github_runner.installation.client.get("repos/#{github_runner.repository_name}/actions/runs/#{github_runner.run_id}/attempts/#{github_runner.run_attempt}")
        rescue Octokit::ClientError, Octokit::ServerError, Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError => ex
          Clog.emit("error contacting GitHub to get run_started_at for runner, skipping completed workflow job insertion", Util.exception_to_hash(ex, into: {github_completed_workflow_job_skipped: {github_runner:}}))
        else
          unless (workflow_run_create_date = run[:run_started_at]&.utc&.to_date)
            Clog.emit("no run_started_at for github workflow job, skipping completed workflow job insertion", {github_completed_workflow_job_skipped: {github_runner:}})
          end
        end
      end

      if workflow_run_create_date
        begin
          allow_database_modifications!
          DB.transaction(savepoint: :only) do
            GithubCompletedWorkflowJob.insert(
              workflow_run_create_date:,
              label: github_runner.label,
              actual_label: github_runner.actual_label || github_runner.label,
              duration: github_runner.duration,
              runner_id: github_runner.id,
              runner_vm_id: github_runner.vm_id,
              vm_family: vm_family || github_runner.billed_vm_size.split("-", 2)[0],
              **github_runner.values.slice(
                :repository_id,
                :job_id,
                :installation_id,
                :created_at,
                :completed_at,
                :run_id,
                :run_attempt,
                :head_branch,
                :workflow_name,
                :job_name,
                :job_created_at,
                :job_started_at,
                :job_completed_at,
                :ready_at,
                :status,
                :conclusion,
                :billed_vm_size,
              ),
            )
          end
        rescue Sequel::DatabaseError => ex
          Clog.emit("failed to insert completed github workflow job", Util.exception_to_hash(ex, into: {github_completed_workflow_job_insert_failure: {github_runner:}}))
        else
          github_runner.skip_deleted_record!
        end
      end
    end

    start_transaction do
      github_runner.destroy
      pop "github runner deleted"
    end
  end
end

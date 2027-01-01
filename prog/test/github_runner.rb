# frozen_string_literal: true

require "octokit"
require "yaml"

class Prog::Test::GithubRunner < Prog::Test::Base
  FAIL_CONCLUSIONS = %w[action_required cancelled failure skipped stale timed_out].freeze
  IN_PROGRESS_CONCLUSIONS = %w[in_progress queued requested waiting pending neutral].freeze
  REPOSITORY_NAME_PREFIX = "tahcloud/github-e2e-tests"
  WORKFLOW_NAME = "test.yml"
  BRANCH_NAME = "main"

  frame_reader :provider, :customer_project_id, :labels, :boot_images, :vm_host_id
  frame_accessor :vm_pool_id, :fail_message, :test_run_id, :gcp_runner_labels

  def self.assemble(test_cases, provider: "metal", vm_host_id: nil)
    service_project = Project.create_with_id(Config.github_runner_service_project_id, name: "Github-Runner-Service-Project")
    Project.create_with_id(Config.vm_pool_project_id, name: "Vm-Pool-Service-Project")
    billing_info_id = BillingInfo.create(stripe_id: "0").id
    customer_project = Project.create(name: "Github-Runner-Customer-Project", billing_info_id:)

    if provider == "aws"
      customer_project.set_ff_aws_alien_runners_ratio(1)
      location = Location.create_with_id(Config.github_runner_aws_location_id, name: "eu-central-1", provider: "aws", project_id: service_project.id, display_name: "aws-e2e", ui_name: "aws-e2e", visible: true)
      Prog::Test::Base.ensure_aws_e2e_credential(location)
    elsif provider == "gcp"
      customer_project.set_ff_aws_alien_runners_ratio(1)
      customer_project.set_ff_gcp_alien_runners_ratio(1)
      location = Location.create_with_id(Config.github_runner_gcp_location_id, name: "gcp-europe-west3", provider: "gcp", project_id: service_project.id, display_name: "gcp-e2e", ui_name: "gcp-e2e", visible: true)
      Prog::Test::Base.ensure_gcp_e2e_credential(location)
      Prog::Vnet::SubnetNexus.assemble(service_project.id, name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME, location_id: location.id, ipv4_range_size: 16, allow_only_ssh: true, id: Config.github_runner_gcp_private_subnet_id)
    else
      customer_project.set_ff_no_alien_runners(true)
    end

    cache_proxy_urls = {}
    x64_url = Config.e2e_cache_proxy_download_url
    cache_proxy_urls[:x64] = x64_url if x64_url && !x64_url.empty?
    arm64_url = Config.e2e_cache_proxy_arm64_download_url
    cache_proxy_urls[:arm64] = arm64_url if arm64_url && !arm64_url.empty?
    customer_project.set_ff_cache_proxy_download_url(cache_proxy_urls) unless cache_proxy_urls.empty?

    # Cover both the early and the old runner registration routes.
    customer_project.set_ff_early_jit_registration([true, false].sample)

    GithubInstallation.create(
      installation_id: Config.e2e_github_installation_id,
      name: "TestUser",
      type: "User",
      project_id: customer_project.id,
      allocator_preferences: {},
      created_at: Time.now - 8 * 24 * 60 * 60,
    )

    # GCP takes only x64 runners of 8, 16 or 30 vCPUs.
    size = (provider == "gcp") ? "premium-8" : "standard-2"
    labels = []
    labels << "ubicloud-#{size}-ubuntu-2204" if test_cases.any? { it["name"].include?("2204") }
    labels << "ubicloud-#{size}-ubuntu-2404" if test_cases.any? { it["name"].include?("2404") }
    labels << "ubicloud-#{size}-ubuntu-2604" if test_cases.any? { it["name"].include?("2604") }

    if provider == "aws"
      labels << "ubicloud-standard-2-arm-ubuntu-2204" if test_cases.any? { it["name"].include?("2204") }
      labels << "ubicloud-standard-2-arm-ubuntu-2404" if test_cases.any? { it["name"].include?("2404") }
      labels << "ubicloud-standard-2-arm-ubuntu-2604" if test_cases.any? { it["name"].include?("2604") }
    end

    boot_images = vm_host_id ? test_cases.flat_map { it["images"] || [] }.uniq : []

    Strand.create(
      prog: "Test::GithubRunner",
      label: "start",
      stack: [{
        "provider" => provider,
        "customer_project_id" => customer_project.id,
        "labels" => labels,
        "gcp_runner_labels" => [],
        "boot_images" => boot_images,
        "vm_host_id" => vm_host_id,
      }],
    )
  end

  label def start
    hop_trigger_test_run unless provider == "metal"

    boot_images.each { vm_host.download_boot_image(it) }
    hop_wait_image_downloads
  end

  label def wait_image_downloads
    nap 5 unless boot_images.count == vm_host.boot_images_dataset.where(name: boot_images).exclude(activated_at: nil).count
    hop_create_vm_pool
  end

  label def create_vm_pool
    label_data = Github.runner_labels[labels.first]
    pool = Prog::Vm::VmPool.assemble(
      size: 2,
      vm_size: label_data["vm_size"],
      boot_image: label_data["boot_image"],
      location_id: Location::GITHUB_RUNNERS_ID,
      storage_size_gib: label_data["storage_size_gib"],
      arch: label_data["arch"],
    ).subject
    self.vm_pool_id = pool.id

    hop_wait_vm_pool_to_be_ready
  end

  label def wait_vm_pool_to_be_ready
    pool = VmPool[vm_pool_id]
    nap 10 unless pool.size == pool.vms_dataset.exclude(provisioned_at: nil).count

    # No need to provision a new VM to the pool when the first one is picked.
    # This simplifies the process of verifying at the end of the test that VMs
    # were correctly picked from the pool.
    pool.update(size: 0)

    pool.vms.each { verify_vm_systemd_units(it) }
    hop_push :trigger_test_run, Prog::Test::VmHostSlices, new_frame: {"slice_ids" => pool.vms.filter_map(&:vm_host_slice_id)}
  end

  label def trigger_test_run
    inputs = {triggered_by: ENV["GITHUB_RUN_ID"], provider:, runners: labels.to_json}
    response = client.post("repos/#{repository_name}/actions/workflows/#{WORKFLOW_NAME}/dispatches", {ref: BRANCH_NAME, inputs:, return_run_details: true})
    unless response
      self.fail_message = "Couldn't trigger workflow"
      hop_clean_resources
    end

    Clog.emit("Triggered GitHub workflow run", {github_workflow_run: {run_id: response[:workflow_run_id], html_url: response[:html_url]}})
    self.test_run_id = response[:workflow_run_id]
    hop_check_test_run
  end

  label def check_test_run
    record_gcp_runner_placement if provider == "gcp"
    run = client.workflow_run(repository_name, test_run_id)
    conclusion = run[:conclusion]
    if FAIL_CONCLUSIONS.include?(conclusion)
      self.fail_message = "Test run failed with conclusion: #{conclusion}"
    elsif IN_PROGRESS_CONCLUSIONS.include?(conclusion) || conclusion.nil?
      nap 15
    end

    if provider == "gcp" && !(missing = labels - gcp_runner_labels).empty?
      self.fail_message ||= "No runner ran on GCP for #{missing.join(", ")}"
    end

    hop_clean_resources
  end

  label def clean_resources
    begin
      client.cancel_workflow_run(repository_name, test_run_id) if test_run_id
    rescue Octokit::Error
      Clog.emit("Workflow run #{test_run_id} has already been finished")
    end

    if GithubRunner.any?
      Clog.emit("Waiting runners to finish their jobs")
      nap 15
    end

    if (pool = VmPool[vm_pool_id])
      unless pool.vms.count.zero?
        self.fail_message = "The runner did not picked from the pool"
      end
      pool.incr_destroy
    end
    GithubRepository.each(&:incr_destroy)

    if VmPool.any?
      Clog.emit("Waiting vm pools to be destroyed")
      nap 15
    end

    if GithubRepository.any?
      Clog.emit("Waiting repositories to be destroyed")
      nap 15
    end

    installation = GithubInstallation.first(project_id: customer_project_id)
    installation.destroy_private_subnets
    unless installation.private_subnets_dataset.empty?
      Clog.emit("Waiting private subnets to be destroyed")
      nap 15
    end

    if (runner_subnet = PrivateSubnet[Config.github_runner_gcp_private_subnet_id])
      runner_subnet.firewalls_dataset.destroy
      runner_subnet.incr_destroy
      Clog.emit("Waiting GCP runner subnet to be destroyed")
      nap 15
    end

    if GcpVpc[location_id: Config.github_runner_gcp_location_id]
      Clog.emit("Waiting GCP runner VPC to be destroyed")
      nap 15
    end

    Project[Config.github_runner_service_project_id]&.destroy
    Project[Config.vm_pool_project_id]&.destroy
    if (project = Project[customer_project_id])
      billing_info = project.billing_info
      project.update(billing_info_id: nil)
      # Skip after_delete as the stripe_id is not valid
      billing_info.delete(force: true)
      project.destroy
    end

    fail_message ? fail_test(fail_message) : hop_finish
  end

  label def finish
    pop "GithubRunner tests are finished!"
  end

  label def failed
    nap 15
  end

  def vm_host
    @vm_host ||= VmHost[vm_host_id]
  end

  def record_gcp_runner_placement
    placed = GithubRunner.where(label: labels).exclude(location_id: nil).select_hash_groups(:location_id, :label)
    self.gcp_runner_labels |= placed.delete(Config.github_runner_gcp_location_id) || []
    self.fail_message ||= "Runners ran outside GCP for #{placed.values.flatten.uniq.join(", ")}" unless placed.empty?
  end

  def repository_name
    "#{REPOSITORY_NAME_PREFIX}-#{provider}"
  end

  def client
    @client ||= Github.installation_client(Config.e2e_github_installation_id, auto_paginate: true)
  end
end

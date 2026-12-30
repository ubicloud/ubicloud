# frozen_string_literal: true

require "stripe"
require_relative "../spec_helper"

RSpec.describe Clover, "github" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }
  let(:installation) { GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project_id: project.id, created_at: Time.now - 10 * 24 * 60 * 60) }
  let(:repository) { GithubRepository.create(name: "test-user/test-repo", installation_id: installation.id) }

  before do
    login(user.email)
    allow(Config).to receive(:github_app_name).and_return("runner-app")
  end

  def expect_runner_load_average_json(path, runner_ubid)
    end_time = Time.at(Time.now.to_i).utc
    start_time = end_time - 30 * 60
    range = {"start" => start_time.to_i.to_s, "end" => end_time.to_i.to_s, "step" => "15"}
    expect(Config).to receive(:victoria_metrics_endpoint_override).and_return("http://victoria-metrics.test").twice
    stub_request(:get, "http://victoria-metrics.test/api/v1/query_range")
      .with(query: {"query" => "sum(runner_queue_ldavg_1{ubicloud_resource_id=\"#{runner_ubid}\"})"}.merge(range))
      .to_return(body: JSON.generate({"status" => "success", "data" => {"resultType" => "matrix", "result" => [{"metric" => {}, "values" => [[end_time.to_i, "1.5"]]}]}}))
    %w[5 15].each do |minutes|
      stub_request(:get, "http://victoria-metrics.test/api/v1/query_range")
        .with(query: {"query" => "sum(runner_queue_ldavg_#{minutes}{ubicloud_resource_id=\"#{runner_ubid}\"})"}.merge(range))
        .to_return(body: JSON.generate({"status" => "success", "data" => {"resultType" => "matrix", "result" => []}}))
    end

    page.driver.get "#{path}/metrics?key=load_average&start=#{start_time.iso8601}&end=#{end_time.iso8601}", {}, {"HTTP_ACCEPT" => "application/json"}

    expect(page.status_code).to eq(200)
    expect(JSON.parse(page.body)).to eq("metrics" => [{"key" => "load_average", "name" => "Load Average", "unit" => "count", "description" => "Average number of runnable and uninterruptible tasks", "series" => [{"labels" => {"name" => "1m"}, "values" => [[end_time.to_i, "1.5"]]}]}])
  end

  def breadcrumbs
    page.all("nav[aria-label=Breadcrumb] a").map { [it.text, it[:href]] }
  end

  def active_tab
    page.all("nav[aria-label=Tabs] a[aria-current]").map(&:text)
  end

  it "disabled when GitHub app name not provided" do
    allow(Config).to receive(:github_app_name).and_return(nil)

    visit project.path
    within "#desktop-menu" do
      expect { click_link "GitHub Runners" }.to raise_error Capybara::ElementNotFound
    end
    expect(page.title).to eq("Ubicloud - #{project.name}")

    visit "#{project.path}/github"
    expect(page.status_code).to eq(501)
    expect(page.body).to eq "GitHub Action Runner integration is not enabled. Set GITHUB_APP_NAME to enable it."
  end

  it "raises forbidden when does not have permissions" do
    project_wo_permissions
    visit "#{project_wo_permissions.path}/github"

    expect(page.title).to eq("Ubicloud - Forbidden")
    expect(page.status_code).to eq(403)
    expect(page).to have_content "Forbidden"
  end

  it "redirects to the first installation if it exists" do
    installation

    visit "#{project.path}/github"

    expect(page.status_code).to eq(200)
    expect(page).to have_current_path("#{project.path}/github/#{installation.ubid}/runner")
    expect(page.title).to eq("Ubicloud - Active Runners")
    expect(breadcrumbs).to eq [["GitHub Runners", "#{project.path}/github"], ["Active Runners", "#"]]
  end

  it "redirects to the setup page if the installation cannot run jobs without billing info" do
    allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
    installation

    visit "#{project.path}/github"

    expect(page).to have_current_path("#{project.path}/github/setup")
    expect(page).to have_content("Step 3 of 4")

    project.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)
    visit "#{project.path}/github"

    expect(page).to have_current_path("#{project.path}/github/#{installation.ubid}/runner")
    expect(page.title).to eq("Ubicloud - Active Runners")
  end

  describe "setup" do
    before do
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
    end

    it "can install GitHub app and add payment method from project" do
      visit "#{project.path}/github/setup"

      expect(page.title).to eq("Ubicloud - GitHub Actions Setup")
      expect(page).to have_content("Step 2 of 4")
      expect(breadcrumbs).to eq [["GitHub Runners", "#"]]
      expect(page).to have_link("Back", href: project.path)
      within "#desktop-menu" do
        expect(page).to have_link("GitHub Runners")
      end

      click_link "Install the Ubicloud GitHub app"
      expect(page.driver.request.session["login_redirect"]).to match(%r{\A/apps/runner-app/installations/new\?state=[A-Za-z0-9_-]{43}\z})

      require "octokit"
      oauth_client = instance_double(Octokit::Client)
      adhoc_client = instance_double(Octokit::Client)
      expect(Github).to receive(:oauth_client).and_return(oauth_client)
      expect(Octokit::Client).to receive(:new).and_return(adhoc_client)
      expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
      expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: [{id: 345, account: {login: "test-user", type: "User"}}]})

      visit "/set_github_installation_project_id/#{project.ubid}"
      visit "/github/callback?code=123123&installation_id=345&state=test-state"
      expect(page).to have_current_path("#{project.path}/github/setup")
      expect(page).to have_content("Step 3 of 4")

      customers_service = instance_double(Stripe::CustomerService)
      payment_methods_service = instance_double(Stripe::PaymentMethodService)
      payment_intents_service = instance_double(Stripe::PaymentIntentService)
      setup_intents_service = instance_double(Stripe::SetupIntentService)
      checkout_sessions_service = instance_double(Stripe::Checkout::SessionService)
      expect(StripeClient).to receive_messages(
        customers: customers_service,
        payment_methods: payment_methods_service,
        payment_intents: payment_intents_service,
        setup_intents: setup_intents_service,
        checkout: instance_double(Stripe::CheckoutService, sessions: checkout_sessions_service),
      )

      # rubocop:disable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:create).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
      expect(payment_intents_service).to receive(:create).and_return(double(Stripe::PaymentIntent, status: "requires_capture", id: "pi_1234567890"))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"customer" => "cs_1234567890", "payment_method" => "pm_1234567890"})
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Test Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}})
      expect(payment_methods_service).to receive(:retrieve).with("pm_1234567890").and_return(Stripe::StripeObject.construct_from("card" => {"brand" => "visa"}, "billing_details" => {}))

      click_button "Add payment method"
      expect(page).to have_current_path("#{project.path}/github/setup")
      expect(page).to have_content("Step 4 of 4")
      expect(page).to have_flash_notice(/Payment method added successfully/)

      click_link "Go to your runners"
      expect(page.title).to eq("Ubicloud - Active Runners")
    end

    it "asks for a project admin to add payment method if user cannot manage billing" do
      installation
      AccessControlEntry.dataset.update(action_id: ActionType::NAME_MAP["Project:github"])

      visit "#{project.path}/github/setup"

      expect(page).to have_content("Step 3 of 4")
      expect(page).to have_no_button("Add payment method")
      expect(page).to have_content("Ask a project admin to add a payment method.")
    end
  end

  describe "setting" do
    it "can connect GitHub account" do
      visit "#{project.path}/github"

      expect(page).to have_current_path("#{project.path}/github/setup")
      click_link "Install the Ubicloud GitHub app"

      expect(page.status_code).to eq(200)
      expect(page.driver.request.session["login_redirect"]).to match(%r{\A/apps/runner-app/installations/new\?state=[A-Za-z0-9_-]{43}\z})
    end

    it "can connect GitHub account before adding payment method" do
      expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)

      visit "#{project.path}/github"

      expect(page).to have_content("Step 2 of 4")
      click_link "Install the Ubicloud GitHub app"

      expect(page.status_code).to eq(200)
      expect(page.driver.request.session["login_redirect"]).to match(%r{\A/apps/runner-app/installations/new\?state=[A-Za-z0-9_-]{43}\z})
    end

    it "can switch between installations" do
      ins1 = GithubInstallation.create(installation_id: 111, name: "test-user", type: "User", project_id: project.id)
      ins2 = GithubInstallation.create(installation_id: 222, name: "test-org", type: "Organization", project_id: project.id)

      visit "#{project.path}/github/#{ins1.ubid}/runner"
      expect(page).to have_css "#installation-switcher h2", exact_text: "test-user"
      expect(page).to have_link "Connect New Account", href: "#{project.path}/github/create"

      click_link "test-org"

      expect(page.status_code).to eq(200)
      expect(page).to have_current_path("#{project.path}/github/#{ins2.ubid}/runner", ignore_query: true)
      expect(page.title).to eq("Ubicloud - Active Runners")
      expect(page).to have_css "#installation-switcher h2", exact_text: "test-org"

      click_link "test-user"

      expect(page.status_code).to eq(200)
      expect(page).to have_current_path("#{project.path}/github/#{ins1.ubid}/runner", ignore_query: true)
      expect(page.title).to eq("Ubicloud - Active Runners")
    end

    it "keeps the current tab when switching between installations" do
      ins1 = GithubInstallation.create(installation_id: 111, name: "test-user", type: "User", project_id: project.id)
      ins2 = GithubInstallation.create(installation_id: 222, name: "test-org", type: "Organization", project_id: project.id)
      repository = GithubRepository.create(name: "test-user/test-repo", installation_id: ins1.id)

      visit "#{project.path}/github/#{ins1.ubid}/cache"
      click_link "test-org"
      expect(page).to have_current_path("#{project.path}/github/#{ins2.ubid}/cache")
      expect(page.title).to eq("Ubicloud - Caches")

      visit "#{project.path}/github/test-user/repository/#{repository.ubid}/job-metrics"
      click_link "test-org"
      expect(page).to have_current_path("#{project.path}/github/#{ins2.ubid}/analytics")
      expect(page.title).to eq("Ubicloud - Analytics")
    end

    it "toggles premium runners for installation" do
      installation.update(allocator_preferences: {}, created_at: Time.utc(2026, 5, 1))

      # enable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#premium_runner_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-premium", {premium_runner_enabled: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.premium_runner_enabled?).to be true
      expect(DB[:audit_log].where(action: "enable_premium").count).to eq(1)

      # no change
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#premium_runner_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-premium", {premium_runner_enabled: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(DB[:audit_log].where(action: "enable_premium").count).to eq(1)

      # disable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#premium_runner_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-premium", {premium_runner_enabled: false, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.premium_runner_enabled?).to be false
      expect(DB[:audit_log].where(action: "disable_premium").count).to eq(1)
    end

    it "shows badge for free premium runner upgrade" do
      now = Time.utc(2026, 6, 1)
      allow(Time).to receive(:now).and_return(now)
      project.set_ff_free_runner_upgrade_until(now + 100)

      visit "#{project.path}/github/#{installation.ubid}/setting"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "You’re eligible for an exclusive 50% off premium runners"
    end

    it "toggles cache for installation" do
      installation.update(cache_enabled: false)

      # enable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache", {cache_enabled: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.cache_enabled).to be true
      expect(DB[:audit_log].where(action: "enable_cache").count).to eq(1)

      # no change
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache", {cache_enabled: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(DB[:audit_log].where(action: "enable_cache").count).to eq(1)

      # disable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache", {cache_enabled: false, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.cache_enabled).to be false
      expect(DB[:audit_log].where(action: "disable_cache").count).to eq(1)
    end

    it "handles case where installation does not exist" do
      installation.update(cache_enabled: false)

      visit "#{project.path}/github/#{installation.ubid}/setting"

      within("form#cache_enabled_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        installation.destroy
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache", {cache_enabled: true, _csrf:}
      end

      expect(page.status_code).to eq(404)
    end

    it "toggles cache scope protection for installation" do
      installation.update(cache_scope_protected: false)

      # enable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_scope_protected_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache-scope", {cache_scope_protected: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.cache_scope_protected).to be true
      expect(DB[:audit_log].where(action: "enable_cache_scope").count).to eq(1)

      # no change
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_scope_protected_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache-scope", {cache_scope_protected: true, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(DB[:audit_log].where(action: "enable_cache_scope").count).to eq(1)

      # disable
      visit "#{project.path}/github/#{installation.ubid}/setting"
      within("form#cache_scope_protected_toggle") do
        _csrf = find_field(name: "_csrf", type: "hidden", visible: :hidden).value
        page.driver.post "#{project.path}/github/#{installation.ubid}/set-cache-scope", {cache_scope_protected: false, _csrf:}
      end
      expect(page.status_code).to eq(302)
      expect(installation.reload.cache_scope_protected).to be false
      expect(DB[:audit_log].where(action: "disable_cache_scope").count).to eq(1)
    end

    it "raises not found when installation doesn't exist" do
      visit "#{project.path}/github/invalid_id"

      expect(page.status_code).to eq(404)
    end
  end

  describe "runner" do
    it "shows no active runner page" do
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "No active runners"
      expect(page).to have_no_content "You’re eligible for an exclusive 50% off premium runners"
      expect(page).to have_no_css "#spending-cutoff-warning"
    end

    it "shows warning when project has exceeded its spending cutoff" do
      project.update(cutoff_at: Time.now)
      visit "#{project.path}/github/#{installation.ubid}/runner"
      within("#spending-cutoff-warning") do
        expect(page).to have_content "This project has exceeded its spending cutoff and cannot create additional runners unless the spending cutoff is increased or removed."
        expect(page).to have_link "the spending cutoff", href: "#{project.path}/billing#cutoff-alert"
      end

      project.update(cutoff_at: Time.now - 60 * 60 * 24 * 45)
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page).to have_no_css "#spending-cutoff-warning"
    end

    it "can list active runners" do
      now = Time.now
      expect(Time).to receive(:now).and_return(now).at_least(:once)
      runner_deleted = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: "my-repo").update(label: "wait_vm_destroy")
      runner_with_job = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud-standard-4-ubuntu-2404", repository_name: "my-repo").subject.update(
        created_at: now + 20,
        ready_at: now - 50,
        runner_id: 2,
        vm_id: Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "runner-vm", size: "premium-4", location_id: Location::GITHUB_RUNNERS_ID).subject.update(allocated_at: now).id,
        location_id: Location::GITHUB_RUNNERS_ID,
        job_id: 123,
        job_name: "test-job",
        run_id: 456,
        workflow_name: "test-workflow",
        job_created_at: now - 60,
        job_started_at: now - 40,
      )
      runner_waiting_job = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: "my-repo").subject.update(ready_at: now - 400, created_at: now)
      runner_not_created = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud-arm", repository_name: "my-repo").subject.update(
        created_at: now - 38,
        vm_id: Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "runner-vm-2", size: "standard-4", arch: "arm64", location_id: Location::GITHUB_RUNNERS_ID).id,
        location_id: Location::GITHUB_RUNNERS_ID,
      )
      runner_concurrency_limit = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud-standard-2", repository_name: "my-repo").update(label: "wait_concurrency_limit").subject.update(created_at: now - 3.68 * 60 * 60)
      runner_custom_label_quota = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud-standard-4", repository_name: "my-repo").update(label: "apply_custom_label_quota").subject.update(created_at: now - 120)
      runner_allocation_slot = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud-standard-2", repository_name: "my-repo").update(label: "wait_allocation_slot").subject.update(created_at: now - 60)

      other_installation = GithubInstallation.create(installation_id: 456, name: "other-user", type: "User", project_id: project.id)
      [
        [now, "standard-2", 15, installation.id],
        [now, "standard-2", 800, repository.id],
        [now, "standard-2", 80_000, other_installation.id],
        [now - 3 * 24 * 60 * 60, "standard-16-arm", 200_000, installation.id],
      ].each do |time, family, amount, resource_id|
        BillingRecord.create(
          project_id: project.id,
          resource_id:,
          resource_name: "Daily Usage #{time.strftime("%Y-%m-%d")}",
          span: Sequel::Postgres::PGRange.new(time, time),
          billing_rate_id: BillingRate.from_resource_properties("GitHubRunnerMinutes", family, "global", false, BILLING_RATE_ACTIVE_AT)["id"],
          amount:,
        )
      end

      visit "#{project.path}/github/#{installation.ubid}/runner"

      expect(page.status_code).to eq(200)
      expect(page.title).to eq("Ubicloud - Active Runners")
      expect(page).to have_no_content runner_deleted.ubid
      displayed_runner_rows = page.all(".table-card tbody tr").map { |row| row.all("td").map(&:text) }
      expect(displayed_runner_rows).to eq [
        ["my-repo", "#{runner_with_job.ubid}\n4 vCPU premium x64 ubuntu-24", "test-job\ntest-workflow", "Running for 40s\nStarted in 20s", ""],
        ["my-repo", "#{runner_waiting_job.ubid}\n2 vCPU standard x64 ubuntu-24", "Waiting for GitHub to assign a job\nReady for 6m 40s", "", ""],
        ["my-repo", "#{runner_not_created.ubid}\n2 vCPU standard arm64 ubuntu-24", "Provisioning an ephemeral virtual machine\nWaiting for 38s", "", ""],
        ["my-repo", "#{runner_allocation_slot.ubid}\n2 vCPU standard x64 ubuntu-24", "Queued for provisioning\nWaiting for 1m", "", ""],
        ["my-repo", "#{runner_custom_label_quota.ubid}\n4 vCPU standard x64 ubuntu-24", "Checking concurrency quota for custom labels\nWaiting for 2m", "", ""],
        ["my-repo", "#{runner_concurrency_limit.ubid}\n2 vCPU standard x64 ubuntu-24", "Reached your concurrency limit\nWaiting for 3h 40m 48s", "", ""],
      ]
      expect(page.all("#current-usages div").map { [it.find("dt").text, it.find("dd").text] }).to eq [
        ["Allocated vCPU", "4 vCPU"],
        ["Requested vCPU", "16 vCPU"],
        ["Today", "$0.82"],
        ["Last 30 Days", "$1600.82"],
      ]
    end

    it "links active runners to their repository, workflow run and job pages" do
      now = Time.now
      today = now.utc.to_date
      job_info = {status: "in_progress", ready_at: now - 40, job_created_at: now - 60, job_started_at: now - 30}
      runner_with_run = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: repository.name).subject
      runner_with_run.update(run_id: 456, run_attempt: 2, job_id: 789, workflow_name: "CI", job_name: "test", **job_info)
      runner_without_run = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: repository.name).subject
      runner_without_run.update(run_id: 457, run_attempt: 1, job_id: 790, workflow_name: "Deploy", job_name: "deploy", **job_info)
      GithubActiveWorkflowRun.create(installation_id: installation.id, repository_id: repository.id, repository_name: repository.name, create_date: today, run_id: 456, run_attempt: 2, event: "push", status: "in_progress", run_started_at: now - 60, display_title: "Fix bug", actor_login: "octocat", cache_scope: "main")
      repository_path = "#{project.path}/github/#{installation.ubid}/repository/#{repository.ubid}"

      visit "#{project.path}/github/#{installation.ubid}/runner"

      within("#runner-#{runner_with_run.ubid}") do
        expect(page).to have_link repository.name, href: "#{project.path}/github/#{installation.ubid}/runs?repository=#{repository.ubid}"
        expect(page).to have_link runner_with_run.ubid, href: "#{repository_path}/run/#{today}/456/2/789"
        expect(page).to have_link "CI", href: "#{repository_path}/run/#{today}/456/2"
        expect(page).to have_link "test", href: "#{repository_path}/run/#{today}/456/2/789"
      end

      within("#runner-#{runner_without_run.ubid}") do
        expect(page).to have_link repository.name, href: "#{project.path}/github/#{installation.ubid}/runs?repository=#{repository.ubid}"
        expect(page).to have_no_link runner_without_run.ubid
        expect(page).to have_content runner_without_run.ubid
        expect(page).to have_link "Deploy", href: "http://github.com/#{repository.name}/actions/runs/457"
        expect(page).to have_link "deploy", href: "http://github.com/#{repository.name}/actions/runs/457/job/790"
      end

      within("#runner-#{runner_with_run.ubid}") { click_link "CI" }
      expect(page.title).to eq "Ubicloud - Run #456"
      expect(page).to have_css "h3", text: "Fix bug"

      visit "#{project.path}/github/#{installation.ubid}/runner"
      within("#runner-#{runner_with_run.ubid}") { click_link "test" }
      expect(page.title).to eq "Ubicloud - Job #789"
      expect(page).to have_css "h3", text: "test"
    end

    it "can terminate runner" do
      runner = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: "my-repo").subject

      visit "#{project.path}/github/#{installation.ubid}/runner"

      expect(page.status_code).to eq(200)
      expect(page).to have_content runner.ubid

      find("#runner-#{runner.ubid} .delete-btn").click
      expect(page).to have_flash_notice("Runner '#{runner.ubid}' forcibly terminated")
    end

    it "raises not found when runner not exists" do
      runner = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: "my-repo").subject
      visit "#{project.path}/github/#{installation.ubid}/runner"
      runner_ubid = runner.ubid
      runner.destroy

      find("#runner-#{runner_ubid} .delete-btn").click
      expect(page.status_code).to eq(404)
    end

    it "shows badge for free premium runner upgrade" do
      project.set_ff_free_runner_upgrade_until(Time.now + 100)

      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "You’re eligible for an exclusive 50% off premium runners"

      find("a", text: /^You’re eligible/).click
      expect(page.status_code).to eq(200)
      expect(page.title).to eq("Ubicloud - GitHub Runner Settings")
    end

    it "shows info about standard runners given premium hardware" do
      installation.update(allocator_preferences: {})

      vm = create_vm(project_id: project.id, name: "upgraded-vm", family: "premium", location_id: Location::GITHUB_RUNNERS_ID, allocated_at: Time.now)
      runner = GithubRunner.create(installation_id: installation.id, repository_name: repository.name, label: "ubicloud-standard-4", vm_id: vm.id, location_id: vm.location_id)
      Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait")

      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "Some of your standard runners were given premium hardware instead, on us."
      expect(page).to have_no_content "Some of your premium runners were given standard hardware instead"

      runner.update(label: "ubicloud-premium-4")
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page).to have_no_content "Some of your standard runners were given premium hardware instead, on us."

      runner.update(label: "ubicloud-standard-4", vm_id: nil, location_id: nil)
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page).to have_content runner.ubid
      expect(page).to have_no_content "Some of your standard runners were given premium hardware instead, on us."
    end

    it "shows info about premium runners given standard hardware" do
      installation.update(allocator_preferences: {"family_filter" => ["premium", "standard"]})

      vm = create_vm(project_id: project.id, name: "downgraded-vm", family: "standard", location_id: Location::GITHUB_RUNNERS_ID, allocated_at: Time.now)
      runner = GithubRunner.create(installation_id: installation.id, repository_name: repository.name, label: "ubicloud-standard-4", vm_id: vm.id, location_id: vm.location_id)
      Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait")

      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "Some of your premium runners were given standard hardware instead"
      expect(page).to have_no_content "Some of your standard runners were given premium hardware instead, on us."

      vm.update(allocated_at: nil)
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page).to have_no_content "Some of your premium runners were given standard hardware instead"

      vm.update(allocated_at: Time.now, arch: "arm64")
      runner.update(label: "ubicloud-standard-4-arm")
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page).to have_no_content "Some of your premium runners were given standard hardware instead"
    end

    it "shows concurrency warning for limited access accounts" do
      installation.project.update(reputation: "limited")
      3.times do |i|
        vm = create_vm(project_id: project.id, name: "test-vm-#{i}", vcpus: 60)
        runner = GithubRunner.create(installation_id: installation.id, repository_name: repository.name, label: "ubicloud-standard-60", vm_id: vm.id, location_id: vm.location_id)
        Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait")
      end
      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.status_code).to eq(200)
      expect(page).to have_content "You've reached your vCPU concurrency limit"
      expect(page).to have_content "we recommend updating your account email to your company email address"
      expect(page).to have_link "updating your account email", href: "/account/change-login"
    end

    it "links the metrics of an active runner to its job page" do
      project.set_ff_github_runner_metrics(true)
      now = Time.now
      today = now.utc.to_date
      runner_with_job = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: repository.name).subject
      runner_with_job.update(run_id: 456, run_attempt: 2, job_id: 789, workflow_name: "CI", job_name: "test", status: "in_progress", ready_at: now - 40, job_created_at: now - 60, job_started_at: now - 30)
      runner_without_job = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: repository.name).subject
      GithubActiveWorkflowRun.create(installation_id: installation.id, repository_id: repository.id, repository_name: repository.name, create_date: today, run_id: 456, run_attempt: 2, event: "push", status: "in_progress", run_started_at: now - 60, display_title: "Fix bug", actor_login: "octocat", cache_scope: "main")
      job_path = "#{project.path}/github/#{installation.ubid}/repository/#{repository.ubid}/run/#{today}/456/2/789"

      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.all("th").map(&:text)).to eq ["Repository", "Runner", "Workflow Job", "", ""]
      expect(page.all("#runner-#{runner_with_job.ubid} td:last-child [title]").map { it[:title] }).to eq ["Metrics", "Terminate"]
      expect(page.all("#runner-#{runner_without_job.ubid} td:last-child [title]").map { it[:title] }).to eq ["Terminate"]
      within("#runner-#{runner_with_job.ubid}") { click_link "Metrics" }

      expect(page).to have_current_path("#{job_path}/charts")
      expect(page.status_code).to eq(200)
      expect(page.title).to eq "Ubicloud - Job #789"
      expect(active_tab).to eq ["Workflow Runs"]
      expect(page.find_by_id("metrics-container")["data-metrics-url"]).to eq(job_path)
      expect(page.all("#time-range option").map(&:text)).to eq(["Since the job started"])
    end

    it "shows no metrics links for active runners when the project does not enable runner metrics" do
      now = Time.now
      runner = Prog::Github::GithubRunnerNexus.assemble(installation, label: "ubicloud", repository_name: repository.name).subject
      runner.update(run_id: 456, run_attempt: 2, job_id: 789, workflow_name: "CI", job_name: "test", status: "in_progress", ready_at: now - 40, job_created_at: now - 60, job_started_at: now - 30)
      GithubActiveWorkflowRun.create(installation_id: installation.id, repository_id: repository.id, repository_name: repository.name, create_date: now.utc.to_date, run_id: 456, run_attempt: 2, event: "push", status: "in_progress", run_started_at: now - 60, display_title: "Fix bug", actor_login: "octocat", cache_scope: "main")

      visit "#{project.path}/github/#{installation.ubid}/runner"
      expect(page.all("#runner-#{runner.ubid} td:last-child [title]").map { it[:title] }).to eq ["Terminate"]
    end
  end

  describe "cache" do
    let(:cache_path) { "#{project.path}/github/#{installation.ubid}/cache" }
    let(:repository_cache_path) { "#{cache_path}?repository=#{repository.ubid}" }

    def create_cache_entry(**)
      GithubCacheEntry.create(key: "k#{Random.rand}", version: "v1", scope: "main", repository_id: repository.id, created_by: "3c9a861c-ab14-8218-a175-875ebb652f7b", committed_at: Time.now, **)
    end

    def cache_usage(scope)
      [scope.all(".cache-usage span").map(&:text), scope.find(".cache-usage meter").then { [it[:value], it[:max]] }]
    end

    it "lists the cache storage use of each repository with cache entries" do
      repository2 = GithubRepository.create(name: "test-user/test-repo2", installation_id: installation.id, extra_cache_storage_gib: 300, last_job_at: Time.now - 600)
      repository3 = GithubRepository.create(name: "test-user/test-repo3", installation_id: installation.id, last_job_at: Time.now - 1200)
      create_cache_entry(size: nil)
      create_cache_entry(size: 800)
      create_cache_entry(size: 20.6 * 1024)
      create_cache_entry(size: 900, repository_id: repository2.id)
      create_cache_entry(size: 1000, repository_id: repository3.id, committed_at: nil)

      visit cache_path

      expect(page.status_code).to eq(200)
      expect(page.find("#repository-picker button").text).to eq "All repositories"
      expect(page.all("#repository-picker a").map { [it.text, it[:href]] }).to eq [
        ["All repositories", cache_path],
        [repository.name, repository_cache_path],
        [repository2.name, "#{cache_path}?repository=#{repository2.ubid}"],
        [repository3.name, "#{cache_path}?repository=#{repository3.ubid}"],
      ]
      expect(page.all("#cache-repositories tbody tr").map { [it.find("a").then { |a| [a.text, a[:href]] }, cache_usage(it)] }).to eq [
        [[repository.name, repository_cache_path], [["3 cache entries", "21.4 KB used of 100 GB"], ["21894", (100 * 1024**3).to_s]]],
        [[repository2.name, "#{cache_path}?repository=#{repository2.ubid}"], [["1 cache entry", "900 B used of 400 GB"], ["900", (400 * 1024**3).to_s]]],
      ]
      expect(page).to have_no_css "#cache-entries"
      expect(page).to have_no_button "Delete Selected Cache Entries"
    end

    it "lists the cache entries of the repository selected with the picker" do
      create_cache_entry(key: "cache-new", size: nil, created_at: Time.now, last_accessed_at: nil)
      create_cache_entry(key: "cache-recent", size: 800, created_at: Time.now - 10 * 60, last_accessed_at: Time.now - 5 * 60)
      entry = create_cache_entry(key: "cache-old", size: 20.6 * 1024, created_at: Time.now - 4 * 24 * 60 * 60, last_accessed_at: Time.now - 3 * 60 * 60)
      repository2 = GithubRepository.create(name: "test-user/test-repo2", installation_id: installation.id, last_job_at: Time.now - 600)
      other_entry = create_cache_entry(repository_id: repository2.id)

      visit cache_path
      within("#repository-picker") { click_link repository.name }

      expect(page).to have_current_path(repository_cache_path)
      expect(page.title).to eq "Ubicloud - Caches"
      expect(page.find("#repository-picker button").text).to eq repository.name
      expect(cache_usage(page.find_by_id("cache-repository"))).to eq [["3 cache entries", "21.4 KB used of 100 GB"], ["21894", (100 * 1024**3).to_s]]
      expect(page.all("#cache-entries tr").map { it.all("td").map { |td| td.text(normalize_ws: true) } }).to eq [
        ["", "cache-new created just now", "main", "", "Never used"],
        ["", "cache-recent created 10 minutes ago", "main", "800 B", "Last used 5 minutes ago"],
        ["", "cache-old created 4 days ago", "main", "20.6 KB", "Last used 3 hours ago"],
      ]
      expect(page.find("span", text: "3 hours ago")[:title]).to eq entry.last_accessed_at.getutc.strftime("%Y-%m-%d %H:%M:%S UTC")
      expect(page).to have_no_css "#entry-#{other_entry.ubid}"
      expect(page).to have_no_css "#cache-repositories"
    end

    it "shows that there are no cache entries" do
      create_cache_entry(committed_at: nil)

      visit cache_path
      expect(page).to have_content "No cache entries"
      expect(page).to have_no_css "#cache-repositories"

      visit repository_cache_path
      expect(page).to have_content "No cache entries"
      expect(cache_usage(page.find_by_id("cache-repository"))).to eq [["0 cache entries", "0 B used of 100 GB"], ["0", (100 * 1024**3).to_s]]
      expect(page).to have_no_button "Delete Selected Cache Entries"
      expect(page).to have_no_button "Delete All"
    end

    it "can delete a cache entry" do
      entry = create_cache_entry(key: "new-cache")
      visit repository_cache_path
      find("#entry-#{entry.ubid} input[type=checkbox]").check
      click_button "Delete Selected Cache Entries"

      expect(DB[:audit_log].where(action: "destroy").count).to eq(1)
      expect(page.title).to eq "Ubicloud - Caches"
      expect(page).to have_flash_notice("1 cache entry scheduled for deletion")
      expect(page).to have_current_path(repository_cache_path)
      ds = Strand.where(prog: "Github::DeleteCacheEntries")
      expect(ds.count).to eq 1
      st = ds.first
      expect(st.stack[0]["subject_id"]).to eq entry.repository_id
      expect(st.stack[0]["cache_entry_ids"]).to eq [entry.id]
    end

    it "can delete multiple cache entries" do
      entry1 = create_cache_entry(key: "cache-1")
      entry2 = create_cache_entry(key: "cache-2")
      create_cache_entry(key: "cache-3")

      visit repository_cache_path
      find("#entry-#{entry1.ubid} input[type=checkbox]").check
      find("#entry-#{entry2.ubid} input[type=checkbox]").check
      click_button "Delete Selected Cache Entries"

      expect(page.title).to eq "Ubicloud - Caches"
      expect(page).to have_flash_notice("2 cache entries scheduled for deletion")
      expect(DB[:audit_log].where(action: "destroy").count).to eq(1)
      data = Strand.where(prog: "Github::DeleteCacheEntries")
        .map { [it.stack[0]["subject_id"], it.stack[0]["cache_entry_ids"].sort] }
      expect(data).to eq [[repository.id, [entry1.id, entry2.id].sort]]
    end

    it "handles no cache entries selected for deletion" do
      create_cache_entry(key: "new-cache")

      visit repository_cache_path
      click_button "Delete Selected Cache Entries"
      expect(page).to have_flash_notice("No cache entries selected for deletion")
      expect(page.title).to eq "Ubicloud - Caches"
      expect(page).to have_current_path(repository_cache_path)
    end

    it "can delete all cache entries for a repository" do
      entry = create_cache_entry(key: "cache-1")
      visit cache_path

      expect(page.status_code).to eq(200)
      expect(page).to have_content "1 cache entry"

      find("#delete-all-#{repository.ubid}").click
      expect(page).to have_flash_notice("Scheduled deletion of existing cache entries")
      expect(page).to have_current_path(cache_path)

      st = Strand.first(prog: "Github::DeleteCacheEntries")
      expect(st.label).to eq "delete_entries"
      st.destroy

      entry.this.delete(force: true)
      find("#delete-all-#{repository.ubid}").click
      expect(page).to have_flash_notice("No existing cache entries to delete")

      st = Strand.first(prog: "Github::DeleteCacheEntries")
      expect(st).to be_nil
    end

    it "keeps the repository selected after deleting all of its cache entries" do
      create_cache_entry(key: "cache-1")
      visit repository_cache_path

      find("#delete-all-#{repository.ubid}").click
      expect(page).to have_flash_notice("Scheduled deletion of existing cache entries")
      expect(page).to have_current_path(repository_cache_path)
    end
  end

  describe "repositories" do
    it "redirects the repositories page to the workflow runs page" do
      visit "#{project.path}/github/#{installation.ubid}/repository"
      expect(page).to have_current_path("#{project.path}/github/#{installation.ubid}/runs")
      expect(page.title).to eq "Ubicloud - Workflow Runs"
      expect(page.all("nav[aria-label=Tabs] a").map(&:text)).to eq ["Active Runners", "Workflow Runs", "Analytics", "Caches", "Settings"]
      expect(page).to have_content "No workflow runs"
    end
  end

  describe "runs" do
    let(:runs_path) { "#{project.path}/github/#{installation.ubid}/runs?repository=#{repository.ubid}" }

    def create_active_run(run_id, run_attempt: 1, **)
      GithubActiveWorkflowRun.create(
        installation_id: installation.id,
        repository_id: repository.id,
        repository_name: repository.name,
        create_date: Time.now.utc.to_date,
        run_id:,
        run_attempt:,
        event: "push",
        status: "queued",
        display_title: "Active #{run_id}-#{run_attempt}",
        actor_login: "octocat",
        cache_scope: "main",
        **,
      )
    end

    def create_completed_run(run_id, create_date: Time.now.utc.to_date, run_attempt: 1, **)
      GithubCompletedWorkflowRun.create_partition(create_date) unless GithubCompletedWorkflowRun.partition_days.include?(create_date)
      now = Time.now
      GithubCompletedWorkflowRun.insert(
        repository_id: repository.id,
        run_id:,
        run_attempt:,
        create_date:,
        installation_id: installation.id,
        created_at: now,
        run_started_at: now,
        completed_at: now,
        event: "push",
        status: "completed",
        conclusion: "success",
        display_title: "Completed #{run_id}-#{run_attempt}",
        actor_login: "octocat",
        duration: 90,
        **,
      )
    end

    def create_completed_job(job_id, create_date: Time.now.utc.to_date, **)
      GithubCompletedWorkflowJob.create_partition(create_date) unless GithubCompletedWorkflowJob.partition_days.include?(create_date)
      now = Time.now
      GithubCompletedWorkflowJob.insert(
        repository_id: repository.id,
        job_id:,
        workflow_run_create_date: create_date,
        installation_id: installation.id,
        runner_id: GithubRunner.generate_uuid,
        runner_vm_id: Vm.generate_uuid,
        completed_at: now,
        run_id: 1005,
        run_attempt: 2,
        workflow_name: "CI",
        job_name: "Completed job #{job_id}",
        job_created_at: now - 60,
        job_started_at: now - 50,
        job_completed_at: now - 5,
        ready_at: now - 55,
        status: "completed",
        conclusion: "failure",
        label: "ubicloud-standard-4",
        actual_label: "ubicloud-standard-4",
        billed_vm_size: "standard-4",
        vm_family: "standard",
        duration: 45,
        **,
      )
    end

    def run_ids
      page.all("#workflow-runs tbody tr").map { it[:id] }
    end

    it "shows empty state with the searched date range if there are no matching runs" do
      today = Time.now.utc.to_date
      create_completed_run(300, create_date: today - 20)

      visit runs_path
      expect(page.status_code).to eq(200)
      expect(page.title).to eq "Ubicloud - Workflow Runs"
      expect(page).to have_content "No workflow runs were created between #{today - 6} and #{today} (UTC)."
      expect(page).to have_no_css ".auto-refresh", visible: :all

      click_link "Older Runs"
      expect(page).to have_current_path("#{runs_path}&date=#{today - 7}")
      expect(page).to have_content "No workflow runs were created between #{today - 13} and #{today - 7} (UTC)."

      click_link "Older Runs"
      expect(page).to have_current_path("#{runs_path}&date=#{today - 14}")
      expect(run_ids).to eq %w[run-300-1]
      expect(page).to have_link "Older Runs", href: "?repository=#{repository.ubid}&date=#{today - 21}"

      visit "#{runs_path}&date=#{today - 36}"
      expect(page).to have_content "No workflow runs were created between #{today - 42} and #{today - 36} (UTC)."
      expect(page).to have_no_content "Older Runs"

      visit "#{runs_path}&date=#{today - 100}"
      expect(page).to have_content "No workflow runs were created between #{today - 42} and #{today - 42} (UTC)."
      expect(page).to have_no_content "Older Runs"
    end

    it "shows details of active and completed workflow runs" do
      now = Time.now
      create_active_run(1006, created_at: now - 65)
      create_active_run(1005, run_attempt: 2, status: "in_progress", run_started_at: now - 125, head_branch: "feature", head_repository_full_name: "contributor/test-repo", commit_hash: "a" * 40, commit_message: "Active 1005-2\n\nDetails", event: "pull_request", actor_login: "alice")
      create_active_run(1004, status: "completed", conclusion: "success", run_started_at: now - 100, completed_at: now - 10, head_branch: "main", head_repository_full_name: repository.name)
      create_active_run(1003, status: "completed", conclusion: nil, completed_at: now - 10, commit_hash: "b" * 40, commit_message: "")
      create_completed_run(503, conclusion: "failure", head_branch: "main", commit_hash: "c" * 40, commit_message: "Fix bug\n\nLonger description")
      create_completed_run(502, conclusion: "action_required", run_started_at: nil, duration: nil)
      create_completed_run(501, conclusion: "cancelled", commit_hash: "d" * 40, actor_login: "dependabot[bot]")

      visit runs_path

      expect(page.status_code).to eq(200)
      expect(page).to have_css ".auto-refresh", visible: :all
      expect(run_ids).to eq %w[run-1006-1 run-1005-2 run-1004-1 run-1003-1 run-503-1 run-502-1 run-501-1]
      expect(page).to have_link "Older Runs", href: "?repository=#{repository.ubid}&date=#{Time.now.utc.to_date - 7}"
      expect(page.all("#workflow-runs th").map(&:text)).to eq ["Workflow Run", "Trigger", "Branch / Commit", "Timing"]

      row = find_by_id("run-1006-1")
      expect(row).to have_content "Queued"
      expect(row).to have_content(/Queued for 1m \d+s/)
      expect(row).to have_content "Created 1 minute ago"
      expect(row.all("span", exact_text: "1 minute ago").map { it[:title] }).to eq [(now - 65).getutc.strftime("%Y-%m-%d %H:%M:%S UTC")] * 2
      expect(row).to have_no_css "a.font-mono"

      row = find_by_id("run-1005-2")
      expect(row).to have_content "pull_request by alice"
      expect(row).to have_link "alice", href: "https://github.com/alice"
      expect(row).to have_css "img[src='https://github.com/alice.png?size=32']"
      expect(row).to have_content "In progress"
      expect(row).to have_css ".status-icon.info[title='In progress']"
      expect(row).to have_content "contributor:feature"
      expect(row).to have_link "aaaaaaa", href: "https://github.com/contributor/test-repo/commit/#{"a" * 40}"
      expect(row).to have_no_content "Details"
      expect(row).to have_content(/Running for 2m \d+s/)
      expect(row).to have_content "Started 2 minutes ago"

      row = find_by_id("run-1004-1")
      expect(row).to have_content "Success"
      expect(row).to have_css ".status-icon.success[title=Success] svg"
      expect(row).to have_content "Took 1m 30s"
      expect(row).to have_no_content "contributor"

      row = find_by_id("run-1003-1")
      expect(row).to have_content "Completed"
      expect(row).to have_link "bbbbbbb", href: "https://github.com/#{repository.name}/commit/#{"b" * 40}"
      expect(row).to have_no_content "Took"
      expect(row).to have_content "Created just now"

      row = find_by_id("run-503-1")
      expect(row).to have_content "Failure"
      expect(row).to have_content "ccccccc Fix bug"
      expect(row).to have_no_content "Longer description"
      expect(row).to have_content "Took 1m 30s"

      row = find_by_id("run-502-1")
      expect(row).to have_content "Action required"
      expect(row).to have_css ".status-icon.warning[title='Action required'] svg"
      expect(row).to have_no_content "Took"
      expect(row).to have_content "Created just now"

      row = find_by_id("run-501-1")
      expect(row).to have_content "Cancelled"
      expect(row).to have_link "ddddddd"
      expect(row).to have_link "dependabot[bot]", href: "https://github.com/dependabot[bot]"
      expect(row).to have_no_css "img"
    end

    it "paginates through active and completed workflow runs" do
      today = Time.now.utc.to_date
      (1002..1026).each { create_active_run(it) }
      create_active_run(1001, run_attempt: 2)
      create_active_run(1001)
      (500..529).each { create_completed_run(it) }
      create_completed_run(400, create_date: today - 10)

      visit runs_path
      expect(run_ids).to eq((1002..1026).reverse_each.map { "run-#{it}-1" })

      click_link "Older Runs"
      expect(page).to have_current_path("#{runs_path}&run_id=1001&run_attempt=2")
      expect(run_ids).to eq(%w[run-1001-2 run-1001-1] + (507..529).reverse_each.map { "run-#{it}-1" })

      click_link "Older Runs"
      expect(page).to have_current_path("#{runs_path}&run_id=506&run_attempt=1&date=#{today}")
      expect(run_ids).to eq((500..506).reverse_each.map { "run-#{it}-1" })

      click_link "Older Runs"
      expect(page).to have_current_path("#{runs_path}&date=#{today - 7}")
      expect(run_ids).to eq %w[run-400-1]
      expect(page).to have_link "Older Runs", href: "?repository=#{repository.ubid}&date=#{today - 14}"
      expect(page).to have_no_css ".auto-refresh", visible: :all
    end

    describe "all repositories" do
      let(:all_runs_path) { "#{project.path}/github/#{installation.ubid}/runs" }
      let(:other_repository) { GithubRepository.create(name: "test-user/other-repo", installation_id: installation.id, last_job_at: Time.now - 60) }

      def create_other_active_run(run_id, **)
        create_active_run(run_id, repository_id: other_repository.id, repository_name: other_repository.name, **)
      end

      it "redirects the workflow runs page of a repository to the workflow runs page with the repository selected" do
        visit "#{project.path}/github/#{installation.ubid}/repository/#{repository.ubid}/runs"
        expect(page).to have_current_path(runs_path)
        expect(page.title).to eq "Ubicloud - Workflow Runs"
      end

      it "lists workflow runs of all repositories, and selects a repository with the picker" do
        now = Time.now
        today = now.utc.to_date
        repository.update(last_job_at: now - 600)
        create_active_run(1001, created_at: now - 30)
        create_other_active_run(2001, created_at: now - 10)
        create_completed_run(501, completed_at: now - 300)
        create_completed_run(2501, repository_id: other_repository.id, completed_at: now - 100)
        create_completed_run(502, completed_at: nil)
        GithubRepository.create(name: "test-user/no-runner-repo", installation_id: installation.id, last_job_at: GithubRepository::NO_RUNNER_LAST_JOB_CUTOFF - 1)
        other_installation = GithubInstallation.create(installation_id: 456, name: "other-user", type: "User", project_id: project.id)
        GithubRepository.create(name: "other-user/other-repo", installation_id: other_installation.id, last_job_at: now)

        visit "#{project.path}/github/#{installation.ubid}/runner"
        click_link "Workflow Runs"
        expect(page).to have_current_path(all_runs_path)
        expect(page.title).to eq "Ubicloud - Workflow Runs"
        expect(active_tab).to eq ["Workflow Runs"]
        expect(breadcrumbs).to eq [["GitHub Runners", "#{project.path}/github"], ["Workflow Runs", "#"]]
        expect(run_ids).to eq %w[run-2001-1 run-1001-1 run-2501-1 run-501-1]
        expect(find_by_id("run-2001-1")).to have_content "other-repo push by octocat"
        expect(find_by_id("run-501-1")).to have_content "test-repo push by octocat"
        expect(find_by_id("run-2501-1")).to have_link "Completed 2501-1", href: "#{project.path}/github/#{installation.ubid}/repository/#{other_repository.ubid}/run/#{today}/2501/1"
        expect(page.find("#repository-picker button").text).to eq "All repositories"
        expect(page.all("#repository-picker a").map { [it.text, it[:href]] }).to eq [
          ["All repositories", all_runs_path],
          [other_repository.name, "#{all_runs_path}?repository=#{other_repository.ubid}"],
          [repository.name, "#{all_runs_path}?repository=#{repository.ubid}"],
        ]

        within("#repository-picker") { click_link repository.name }
        expect(page).to have_current_path(runs_path)
        expect(active_tab).to eq ["Workflow Runs"]
        expect(page.find("#repository-picker button").text).to eq repository.name
        expect(run_ids).to eq %w[run-1001-1 run-502-1 run-501-1]
        expect(find_by_id("run-1001-1")).to have_no_content "test-repo"
      end

      it "paginates through workflow runs of all repositories" do
        now = Time.at(Time.now.to_i)
        (1..26).each { (it.even? ? method(:create_other_active_run) : method(:create_active_run)).call(1000 + it, created_at: now - 100 + it) }
        (1..30).each { create_completed_run(500 + it, repository_id: it.even? ? other_repository.id : repository.id, completed_at: now - 1000 + it) }

        visit all_runs_path
        expect(run_ids).to eq((1002..1026).reverse_each.map { "run-#{it}-1" })

        click_link "Older Runs"
        expect(run_ids).to eq(["run-1001-1"] + (507..530).reverse_each.map { "run-#{it}-1" })

        click_link "Older Runs"
        expect(run_ids).to eq((501..506).reverse_each.map { "run-#{it}-1" })
        expect(page).to have_link "Older Runs", href: "?date=#{now.utc.to_date - 7}"

        visit "#{all_runs_path}?run_id=1001&run_attempt=1"
        expect(run_ids.first).to eq "run-1026-1"
      end

      it "returns 404 for a repository of another installation" do
        other_installation = GithubInstallation.create(installation_id: 456, name: "other-user", type: "User", project_id: project.id)
        repository_of_other_installation = GithubRepository.create(name: "other-user/other-repo", installation_id: other_installation.id)

        visit "#{all_runs_path}?repository=#{repository_of_other_installation.ubid}"
        expect(page.status_code).to eq(404)
      end
    end

    describe "analytics" do
      let(:job_metrics_path) { "#{project.path}/github/#{installation.ubid}/analytics?repository=#{repository.ubid}" }

      def job_metrics_stats
        page.all("#job-metrics-stats div").to_h { [it.find("dt").text, it.find("dd").text] }
      end

      def job_metrics_rows
        page.all("#job-metrics-workflows tbody tr").map { |tr| tr.all("td").map(&:text) }
      end

      def job_metrics_bars
        page.all("#job-metrics-workflows tbody tr").map { |tr| tr.all("rect").drop(1).map { it[:width] } }
      end

      it "shows empty state if there are no completed jobs in the last 7 days" do
        create_completed_job(300, create_date: Time.now.utc.to_date - 7)

        visit job_metrics_path
        expect(page.status_code).to eq(200)
        expect(page.title).to eq "Ubicloud - Analytics"
        expect(page).to have_content "No job metrics"
        expect(page).to have_content "No completed jobs are available from the last 7 days."
        expect(page).to have_no_css "#job-metrics-scope"
        expect(page).to have_no_css "#job-metrics-stats"
        expect(page).to have_no_css "#job-metrics-workflows"
      end

      it "shows metrics for jobs from the last 7 days grouped by workflow" do
        today = Time.now.utc.to_date
        create_completed_job(300, create_date: today - 7, duration: 10_000)
        create_completed_job(301, create_date: today - 6, duration: 30, conclusion: "success")
        create_completed_job(302, create_date: today - 3, duration: 60, conclusion: "success")
        create_completed_job(303, duration: 90)
        create_completed_job(304, duration: 600, conclusion: "success")
        create_completed_job(305, duration: 3700, workflow_name: "Deploy", conclusion: "success")
        create_completed_job(306, duration: 45, workflow_name: nil, conclusion: "cancelled")

        visit job_metrics_path
        expect(page.status_code).to eq(200)
        expect(page.find_by_id("job-metrics-scope").text).to eq "Metrics for all jobs in the last 7 days, grouped by workflow"
        expect(job_metrics_stats).to eq(
          "Jobs" => "6",
          "Success Rate" => "66.7%",
          "Workflows" => "3",
          "Runner Time" => "1h 15m 25s",
        )
        expect(job_metrics_rows).to eq [
          ["Deploy", "1", "100.0%", "1h 1m 40s", "1h 1m 40s", "1h 1m 40s", "1h 1m 40s", "1h 1m 40s", ""],
          ["CI", "4", "75.0%", "1m", "10m", "10m", "10m", "13m", ""],
          ["Unnamed workflow", "1", "0.0%", "45s", "45s", "45s", "45s", "45s", ""],
        ]
        expect(job_metrics_bars).to eq [
          ["100.0%", "100.0%"],
          ["16.22%", "1.62%"],
          ["1.22%", "1.22%"],
        ]
        expect(page).to have_css "#job-metrics-workflows td[title='Median: 1m, p90: 10m']"
      end

      it "shows metrics for the last 1000 jobs" do
        today = Time.now.utc.to_date
        create_completed_job(1, duration: 5000, create_date: today - 1, completed_at: Time.now - 24 * 60 * 60)
        now = Time.now
        GithubCompletedWorkflowJob.import(
          %i[repository_id job_id workflow_run_create_date installation_id runner_id runner_vm_id completed_at run_id run_attempt workflow_name job_name job_created_at job_started_at ready_at status conclusion label actual_label billed_vm_size vm_family duration],
          (2..1001).map { [repository.id, it, today, installation.id, GithubRunner.generate_uuid, Vm.generate_uuid, now, 1, 1, "CI", "Job #{it}", now, now, now, "completed", "failure", "ubicloud", "ubicloud", "standard-2", "standard", it] },
        )

        visit job_metrics_path
        expect(page.find_by_id("job-metrics-scope").text).to eq "Metrics for 1000 recent jobs, grouped by workflow"
        expect(job_metrics_stats).to include(
          "Jobs" => "1000",
          "Success Rate" => "0.0%",
          "Workflows" => "1",
        )
        expect(job_metrics_rows).to eq [["CI", "1000", "0.0%", "8m 21s", "15m 1s", "16m 31s", "16m 41s", "139h 18m 20s", ""]]
      end

      it "redirects the job metrics page of a repository to the analytics page with the repository selected" do
        visit "#{project.path}/github/#{installation.ubid}/repository/#{repository.ubid}/job-metrics"
        expect(page).to have_current_path(job_metrics_path)
        expect(page.title).to eq "Ubicloud - Analytics"
        expect(page.find("#repository-picker button").text).to eq repository.name
      end

      it "shows metrics of all repositories grouped by repository and workflow" do
        other_repository = GithubRepository.create(name: "test-user/other-repo", installation_id: installation.id, last_job_at: Time.now)
        create_completed_job(301, duration: 60)
        create_completed_job(302, duration: 120)
        create_completed_job(303, duration: 600, repository_id: other_repository.id)
        create_completed_job(304, duration: 300, repository_id: other_repository.id, workflow_name: "Deploy", conclusion: "success")

        visit "#{project.path}/github/#{installation.ubid}/runner"
        click_link "Analytics"
        expect(page).to have_current_path("#{project.path}/github/#{installation.ubid}/analytics")
        expect(page.title).to eq "Ubicloud - Analytics"
        expect(active_tab).to eq ["Analytics"]
        expect(breadcrumbs).to eq [["GitHub Runners", "#{project.path}/github"], ["Analytics", "#"]]
        expect(page.find("#repository-picker button").text).to eq "All repositories"
        expect(page.find_by_id("job-metrics-scope").text).to eq "Metrics for all jobs in the last 7 days, grouped by repository and workflow"
        expect(job_metrics_stats).to eq("Jobs" => "4", "Success Rate" => "25.0%", "Workflows" => "3", "Runner Time" => "18m")
        expect(job_metrics_rows).to eq [
          ["CI\nother-repo", "1", "0.0%", "10m", "10m", "10m", "10m", "10m", ""],
          ["Deploy\nother-repo", "1", "100.0%", "5m", "5m", "5m", "5m", "5m", ""],
          ["CI\ntest-repo", "2", "0.0%", "1m", "2m", "2m", "2m", "3m", ""],
        ]
      end
    end

    describe "run" do
      let(:run_path_prefix) { "#{project.path}/github/#{installation.ubid}/repository/#{repository.ubid}/run" }

      def create_runner(job_id, **)
        GithubRunner.create(
          installation_id: installation.id,
          repository_id: repository.id,
          repository_name: repository.name,
          label: "ubicloud",
          run_id: 1005,
          run_attempt: 2,
          job_id:,
          job_name: "Runner job #{job_id}",
          **,
        )
      end

      def job_ids
        page.all("#workflow-jobs tbody tr").map { it[:id] }
      end

      it "shows details of an active workflow run and its jobs" do
        now = Time.now
        today = Time.now.utc.to_date
        create_active_run(1005, run_attempt: 2, status: "in_progress", run_started_at: now - 125, head_branch: "feature", commit_hash: "a" * 40, commit_message: "Active 1005-2", event: "pull_request", actor_login: "alice")
        create_runner(30, workflow_name: "CI", status: "in_progress", job_created_at: now - 90, ready_at: now - 85, job_started_at: now - 80, label: "ubicloud-arm")
        create_runner(31, status: "completed", conclusion: "success", job_created_at: now - 90, ready_at: now - 85, job_started_at: now - 80, completed_at: now - 20)
        create_runner(32, status: "queued", job_created_at: now - 70)
        create_runner(33, status: "queued")
        create_completed_job(20)

        visit runs_path
        click_link "Active 1005-2"
        expect(page).to have_current_path("#{run_path_prefix}/#{today}/1005/2")

        expect(page.status_code).to eq(200)
        expect(page.title).to eq "Ubicloud - Run #1005"
        expect(page).to have_css ".auto-refresh", visible: :all
        expect(page).to have_content "In progress"
        expect(page).to have_content "CI"
        expect(page).to have_content "pull_request by alice"
        expect(page).to have_content "Attempt #2"
        expect(page).to have_content "feature"
        expect(page).to have_link "aaaaaaa", href: "https://github.com/#{repository.name}/commit/#{"a" * 40}"
        expect(page).to have_content(/Running for 2m \d+s/)
        expect(page).to have_link "View on GitHub", href: "https://github.com/#{repository.name}/actions/runs/1005/attempts/2"
        expect(job_ids).to eq %w[job-30 job-31 job-32 job-33 job-20]

        row = find_by_id("job-30")
        expect(row).to have_link "Runner job 30", href: "#{run_path_prefix}/#{today}/1005/2/30"
        expect(row).to have_content "In progress"
        expect(row).to have_content "ubicloud-arm"
        expect(row).to have_content(/Running for 1m \d+s/)
        expect(row).to have_content "Started 1 minute ago"

        row = find_by_id("job-31")
        expect(row).to have_content "Success"
        expect(row).to have_content "Took 1m"
        expect(row).to have_content "Started 1 minute ago"

        row = find_by_id("job-32")
        expect(row).to have_content "Queued"
        expect(row).to have_content(/Queued for 1m \d+s/)
        expect(row).to have_no_content "Started"

        row = find_by_id("job-33")
        expect(row).to have_content "Queued"
        expect(row).to have_no_content "Queued for"
        expect(row).to have_no_content "Started"

        row = find_by_id("job-20")
        expect(row).to have_link "Completed job 20", href: "#{run_path_prefix}/#{today}/1005/2/20"
        expect(row).to have_content "Failure"
        expect(row).to have_content "ubicloud-standard-4"
        expect(row).to have_content "Took 45s"
        expect(row).to have_content "Started just now"
      end

      it "shows details of a completed workflow run and its jobs" do
        today = Time.now.utc.to_date
        create_completed_run(1005, create_date: today - 2, run_attempt: 2)
        create_completed_job(20, create_date: today - 2, conclusion: "success")
        create_completed_job(21, create_date: today - 2)

        visit "#{runs_path}&date=#{today}"
        expect(breadcrumbs).to eq [
          ["GitHub Runners", "#{project.path}/github"],
          ["Workflow Runs", "#"],
        ]

        click_link "Completed 1005-2"
        expect(page).to have_current_path("#{run_path_prefix}/#{today - 2}/1005/2")

        expect(page.status_code).to eq(200)
        expect(breadcrumbs).to eq [
          ["GitHub Runners", "#{project.path}/github"],
          ["Workflow Runs", runs_path],
          ["Run #1005", "#"],
        ]
        expect(active_tab).to eq ["Workflow Runs"]
        expect(page).to have_no_css ".auto-refresh", visible: :all
        expect(page).to have_content "Took 1m 30s"
        expect(job_ids).to eq %w[job-20 job-21]
        expect(find_by_id("job-20")).to have_content "Success"
        expect(find_by_id("job-21")).to have_content "Failure"

        click_link "Completed job 21"
        expect(page).to have_current_path("#{run_path_prefix}/#{today - 2}/1005/2/21")
        expect(page.title).to eq "Ubicloud - Job #21"
        expect(breadcrumbs).to eq [
          ["GitHub Runners", "#{project.path}/github"],
          ["Workflow Runs", runs_path],
          ["Run #1005", "#{run_path_prefix}/#{today - 2}/1005/2"],
          ["Job #21", "#"],
        ]

        within("nav[aria-label=Breadcrumb]") { click_link "Workflow Runs" }
        expect(page).to have_current_path(runs_path)
      end

      it "shows empty state for a workflow run without jobs" do
        today = Time.now.utc.to_date
        create_completed_run(1005)

        visit "#{run_path_prefix}/#{today}/1005/1"
        expect(page.status_code).to eq(200)
        expect(page).to have_content "Completed 1005-1"
        expect(page).to have_no_content "Attempt #"
        expect(page).to have_content "No workflow jobs"
        expect(page).to have_no_css "#workflow-jobs thead"
      end

      it "returns 404 for missing workflow run or invalid date" do
        today = Time.now.utc.to_date
        create_completed_run(1005)

        visit "#{run_path_prefix}/#{today}/1005/2"
        expect(page.status_code).to eq(404)

        visit "#{run_path_prefix}/#{today - 1}/1005/1"
        expect(page.status_code).to eq(404)

        visit "#{run_path_prefix}/2026-02-30/1005/1"
        expect(page.status_code).to eq(404)
      end

      describe "job" do
        it "shows details of a completed job for an active workflow run" do
          now = Time.now
          today = Time.now.utc.to_date
          create_active_run(1005, run_attempt: 2, status: "in_progress", run_started_at: now - 125, head_branch: "feature", commit_hash: "a" * 40, commit_message: "Fix bug\n\nLonger explanation", event: "pull_request", actor_login: "alice")
          runner_id = GithubRunner.generate_uuid
          create_completed_job(20, runner_id:, head_branch: "feature", job_created_at: now - 125, job_started_at: now - 50, job_completed_at: now - 5, label: "ubicloud-standard-4-arm", actual_label: "custom-label", billed_vm_size: "standard-4-arm", duration: 50)

          visit "#{run_path_prefix}/#{today}/1005/2/20"
          expect(page.status_code).to eq(200)
          expect(page.title).to eq "Ubicloud - Job #20"
          expect(page).to have_no_css ".auto-refresh", visible: :all
          expect(page).to have_css "h3", text: "Completed job 20"
          expect(page).to have_content "Failure"
          expect(page).to have_content "pull_request by alice"
          expect(page).to have_link "alice", href: "https://github.com/alice"
          expect(page).to have_content(/feature\s+aaaaaaa Fix bug/)
          expect(page).to have_link "aaaaaaa", href: "https://github.com/#{repository.name}/commit/#{"a" * 40}"
          expect(page).to have_no_content "Longer explanation"
          expect(page).to have_link "View on GitHub", href: "https://github.com/#{repository.name}/actions/runs/1005/job/20"

          rows = page.all("dl > div").to_h { [it.find("dt").text, it.find("dd").text] }
          time_format = "%Y-%m-%d %H:%M:%S UTC"
          expect(rows).to eq(
            "Started In" => "1m 15s",
            "Duration" => "50s",
            "Cost" => "$0.002 (1 min)",
            "Workflow Run" => "1005",
            "Workflow Name" => "CI",
            "Label" => "ubicloud-standard-4-arm",
            "Runner" => "4 vCPU standard arm64 ubuntu-24",
            "Runner ID" => UBID.to_ubid(runner_id),
            "Job ID" => "20",
            "Created At" => (now - 125).getutc.strftime(time_format),
            "Started At" => (now - 50).getutc.strftime(time_format),
            "Completed At" => (now - 5).getutc.strftime(time_format),
          )

          click_link "1005"
          expect(page).to have_current_path("#{run_path_prefix}/#{today}/1005/2")
        end

        it "shows details of a completed job for a completed workflow run" do
          today = Time.now.utc.to_date
          create_completed_run(1005, create_date: today - 2)
          now = Time.now
          completed_at = now - 3
          create_completed_job(20, create_date: today - 2, run_attempt: 1, workflow_name: nil, conclusion: "success", job_completed_at: nil, completed_at:, duration: 147, job_created_at: now - 210, job_started_at: now - 200, label: "ubicloud-premium-8", billed_vm_size: "premium-8", vm_family: "premium")

          visit "#{run_path_prefix}/#{today - 2}/1005/1/20"
          expect(page.status_code).to eq(200)
          expect(page).to have_content "Success"
          expect(page).to have_content "push by octocat"
          expect(page).to have_no_css "a.font-mono"

          rows = page.all("dl > div").to_h { [it.find("dt").text, it.find("dd").text] }
          expect(rows).to include(
            "Started In" => "10s",
            "Duration" => "2m 27s",
            "Cost" => "$0.024 (3 min)",
            "Workflow Name" => "-",
            "Workflow Run" => "1005",
            "Runner" => "8 vCPU premium x64 ubuntu-24",
            "Completed At" => completed_at.getutc.strftime("%Y-%m-%d %H:%M:%S UTC"),
          )
          expect(page).to have_css ".runner-labels .premium", text: "premium"
        end

        it "shows metrics of a completed job for its run window when the project enables runner metrics" do
          project.set_ff_github_runner_metrics(true)
          now = Time.now
          today = Time.now.utc.to_date
          create_active_run(1005, run_attempt: 2)
          create_completed_job(20, job_started_at: now - 1200, job_completed_at: now - 5)

          visit "#{run_path_prefix}/#{today}/1005/2/20"
          within("#job-submenu") { click_link "Metrics" }
          expect(page).to have_current_path("#{run_path_prefix}/#{today}/1005/2/20/charts")
          expect(page.status_code).to eq(200)
          container = page.find_by_id("metrics-container")
          expect(container["data-metrics-url"]).to eq("#{run_path_prefix}/#{today}/1005/2/20")
          expect(container["data-start"]).to eq((now - 1200).utc.iso8601)
          expect(container["data-end"]).to eq((now - 5).utc.iso8601)
          expect(page.all("#time-range option").map(&:text)).to eq(["Whole job", "Last 5 minutes", "Last 15 minutes"])
          expect(page.all(".metric-chart").map { it["data-metric-key"] }).to eq(Metrics::GITHUB_RUNNER_METRICS.keys.map(&:to_s))
        end

        it "shows a completed job whose metrics are too old to query without the sidebar" do
          project.set_ff_github_runner_metrics(true)
          create_active_run(1005, run_attempt: 2)
          create_completed_job(20, job_started_at: Time.now - 7 * 24 * 60 * 60 + 60)

          visit "#{run_path_prefix}/#{Time.now.utc.to_date}/1005/2/20"
          expect(page.status_code).to eq(200)
          expect(page).to have_no_css "#job-submenu"
        end

        it "returns the metrics of a completed job's runner as JSON" do
          project.set_ff_github_runner_metrics(true)
          today = Time.now.utc.to_date
          create_active_run(1005, run_attempt: 2)
          runner_id = GithubRunner.generate_uuid
          create_completed_job(20, runner_id:)

          expect_runner_load_average_json("#{run_path_prefix}/#{today}/1005/2/20", UBID.to_ubid(runner_id))
        end

        it "shows details of an active job" do
          now = Time.now
          today = now.utc.to_date
          create_active_run(1005, run_attempt: 2, status: "in_progress", run_started_at: now - 125)
          vm = create_vm(project_id: project.id, name: "runner-vm", family: "premium", location_id: Location::GITHUB_RUNNERS_ID)
          runner = create_runner(30, workflow_name: "CI", status: "in_progress", label: "ubicloud-standard-2", vm_id: vm.id, location_id: vm.location_id, ready_at: now - 90, job_created_at: now - 95, job_started_at: now - 85)

          visit "#{run_path_prefix}/#{today}/1005/2"
          click_link "Runner job 30"
          expect(page).to have_current_path("#{run_path_prefix}/#{today}/1005/2/30")

          expect(page.status_code).to eq(200)
          expect(page.title).to eq "Ubicloud - Job #30"
          expect(page).to have_css ".auto-refresh", visible: :all
          expect(page).to have_css "h3", text: "Runner job 30"
          expect(page).to have_content "In progress"
          expect(page).to have_link "View on GitHub", href: "https://github.com/#{repository.name}/actions/runs/1005/job/30"

          rows = page.all("dl > div").to_h { [it.find("dt").text, it.find("dd").text] }
          time_format = "%Y-%m-%d %H:%M:%S UTC"
          expect(rows["Duration"]).to match(/\A1m 2\ds\z/)
          expect(rows.except("Duration")).to eq(
            "Started In" => "10s",
            "Cost" => "- (pending)",
            "Workflow Run" => "1005",
            "Workflow Name" => "CI",
            "Label" => "ubicloud-standard-2",
            "Runner" => "2 vCPU premium x64 ubuntu-24",
            "Runner ID" => runner.ubid,
            "Job ID" => "30",
            "Created At" => (now - 95).getutc.strftime(time_format),
            "Started At" => (now - 85).getutc.strftime(time_format),
            "Completed At" => "-",
          )

          runner.update(status: "completed", conclusion: "success", completed_at: now - 5, job_completed_at: now - 6)
          visit "#{run_path_prefix}/#{today}/1005/2/30"
          rows = page.all("dl > div").to_h { [it.find("dt").text, it.find("dd").text] }
          expect(rows).to include("Duration" => "1m 20s", "Completed At" => (now - 6).getutc.strftime(time_format))
        end

        it "shows details of an active job that has not started" do
          today = Time.now.utc.to_date
          create_active_run(1005, run_attempt: 2)
          create_runner(30, status: "queued", label: "ubicloud-standard-4-arm")

          visit "#{run_path_prefix}/#{today}/1005/2/30"
          expect(page.status_code).to eq(200)
          expect(page).to have_content "Queued"

          rows = page.all("dl > div").to_h { [it.find("dt").text, it.find("dd").text] }
          expect(rows).to include(
            "Started In" => "-",
            "Duration" => "-",
            "Runner" => "4 vCPU standard arm64 ubuntu-24",
            "Created At" => "-",
            "Started At" => "-",
          )
        end

        it "shows metrics of an active job since it started when the project enables runner metrics" do
          project.set_ff_github_runner_metrics(true)
          now = Time.now
          today = now.utc.to_date
          create_active_run(1005, run_attempt: 2, status: "in_progress")
          create_runner(30, status: "in_progress", label: "ubicloud-standard-2", ready_at: now - 1205, job_created_at: now - 1210, job_started_at: now - 1200)

          visit "#{run_path_prefix}/#{today}/1005/2/30"
          expect(page).to have_css ".auto-refresh", visible: :all
          within("#job-submenu") { click_link "Metrics" }
          expect(page).to have_current_path("#{run_path_prefix}/#{today}/1005/2/30/charts")
          expect(page).to have_no_css ".auto-refresh", visible: :all
          container = page.find_by_id("metrics-container")
          expect(container["data-start"]).to eq((now - 1200).utc.iso8601)
          expect(container["data-end"]).to be_nil
          expect(page.all("#time-range option").map(&:text)).to eq(["Since the job started", "Last 5 minutes", "Last 15 minutes"])
        end

        it "shows an active job that has not started without the sidebar" do
          project.set_ff_github_runner_metrics(true)
          create_active_run(1005, run_attempt: 2)
          create_runner(30, status: "queued", label: "ubicloud-standard-2")

          visit "#{run_path_prefix}/#{Time.now.utc.to_date}/1005/2/30"
          expect(page.status_code).to eq(200)
          expect(page).to have_no_css "#job-submenu"
        end

        it "returns the metrics of an active job's runner as JSON" do
          project.set_ff_github_runner_metrics(true)
          create_active_run(1005, run_attempt: 2)
          runner = create_runner(30, status: "in_progress")

          expect_runner_load_average_json("#{run_path_prefix}/#{Time.now.utc.to_date}/1005/2/30", runner.ubid)
        end

        it "returns 404 for missing job" do
          today = Time.now.utc.to_date
          create_active_run(1005, run_attempt: 2)
          create_runner(30, status: "in_progress", run_attempt: 1)
          create_completed_job(20)
          create_completed_job(21, run_attempt: 1)
          create_completed_run(1006)
          create_runner(40, status: "in_progress", run_id: 1006, run_attempt: 1)

          visit "#{run_path_prefix}/#{today}/1005/2/30"
          expect(page.status_code).to eq(404)

          visit "#{run_path_prefix}/#{today}/1006/1/40"
          expect(page.status_code).to eq(404)

          visit "#{run_path_prefix}/#{today}/1005/2/21"
          expect(page.status_code).to eq(404)

          visit "#{run_path_prefix}/#{today}/1005/1/20"
          expect(page.status_code).to eq(404)
        end
      end
    end
  end
end

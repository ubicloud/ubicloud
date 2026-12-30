# frozen_string_literal: true

require_relative "spec_helper"
require "octokit"

RSpec.describe Clover, "github" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:installation) { GithubInstallation.create(installation_id: 123, project_id: project.id, name: "test-user", type: "User") }
  let(:oauth_client) { instance_double(Octokit::Client) }
  let(:adhoc_client) { instance_double(Octokit::Client) }

  before do
    login(user.email)

    allow(Config).to receive(:github_app_name).and_return("runner-app")
    allow(Github).to receive(:oauth_client).and_return(oauth_client)
    allow(Octokit::Client).to receive(:new).and_return(adhoc_client)
  end

  it "fails if code or installation_id parameters are missing or invalid" do
    expect(oauth_client).not_to receive(:exchange_code_for_token)

    ["/github/callback", "/github/callback?code=123123", "/github/callback?installation_id=345", "/github/callback?code=123123&installation_id=abc", "/github/callback?code=123123&installation_id=0"].each do |path|
      visit path
      expect(page.title).to eq("Ubicloud - Projects")
      expect(page).to have_flash_error("Invalid parameters submitted in GitHub callback")
    end
  end

  it "redirects to github page if already installed" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})

    visit "/github/callback?code=123123&installation_id=#{installation.installation_id}"

    expect(page.title).to eq("Ubicloud - Active Runners")
    expect(page).to have_flash_notice("GitHub runner integration is already enabled for #{project.name} project.")
  end

  it "raises forbidden when does not have permissions to access already enabled installation" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    project
    installation
    AccessControlEntry.dataset.update(action_id: ActionType::NAME_MAP["Project:view"])

    visit "/github/callback?code=123123&installation_id=#{installation.installation_id}"

    expect(page.title).to eq("Ubicloud - Forbidden")
    expect(page.status_code).to eq(403)
    expect(page).to have_content "Forbidden"
  end

  it "fails if project not found at session" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(Clog).to receive(:emit).with("GitHub callback failed due to lack of project in the session", {installation_failed: {id: 345, account_ubid: user.ubid}}).and_call_original

    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - Projects")
    expect(page).to have_flash_error("You should initiate the GitHub App installation request from the project's GitHub runner integration page.")
    expect(GithubInstallation[installation_id: 345]).to be_nil
  end

  ["", "&state=", "&state=other-state"].each do |state_param|
    it "fails and clears the session if the state is #{state_param.empty? ? "missing" : "invalid"} (#{state_param.inspect})" do
      expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
      expect(adhoc_client).not_to receive(:get)

      visit "/set_github_installation_project_id/#{project.ubid}"
      visit "/github/callback?code=123123&installation_id=345#{state_param}"

      expect(page.title).to eq("Ubicloud - Projects")
      expect(page).to have_flash_error("You should initiate the GitHub App installation request from the project's GitHub runner integration page.")
      expect(page.driver.request.session).not_to include("github_installation_project_id", "github_installation_state")
      expect(GithubInstallation[installation_id: 345]).to be_nil
    end
  end

  it "does not allow reusing the state" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").twice.and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: []})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"
    expect(page).to have_flash_error(/^GitHub App installation failed.*/)

    visit "/github/callback?code=123123&installation_id=345&state=test-state"
    expect(page.title).to eq("Ubicloud - Projects")
    expect(page).to have_flash_error("You should initiate the GitHub App installation request from the project's GitHub runner integration page.")
  end

  it "fails if the state is valid but the account cannot access the project in session" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(Clog).to receive(:emit).with("GitHub callback failed due to lack of project in the session", {installation_failed: {id: 345, account_ubid: user.ubid}}).and_call_original
    other_project = create_account("other@example.com").create_project_with_default_policy("other-project")

    visit "/set_github_installation_project_id/#{other_project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - Projects")
    expect(page).to have_flash_error("You should initiate the GitHub App installation request from the project's GitHub runner integration page.")
    expect(GithubInstallation[installation_id: 345]).to be_nil
  end

  it "creates installation using the state generated when starting the installation" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: [{id: 345, account: {id: 678, login: "test-user", type: "User"}}]})

    visit "#{project.path}/github/create"
    # The test browser follows the redirect to github.com, which has its own session.
    login_redirect = page.driver.request.session["login_redirect"]
    expect(login_redirect).to match(%r{\A/apps/runner-app/installations/new\?state=[A-Za-z0-9_-]{43}\z})
    state = login_redirect.split("state=").last

    visit "http://www.example.com/github/callback?code=123123&installation_id=345&state=#{state}"

    expect(page.title).to eq("Ubicloud - Active Runners")
    expect(page).to have_flash_notice("GitHub runner integration is enabled for #{project.name} project.")
    expect(GithubInstallation[installation_id: 345].project_id).to eq(project.id)
    expect(page.driver.request.session).not_to include("github_installation_project_id", "github_installation_state")
  end

  it "raises forbidden when does not have permissions to the project in session" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})

    visit "/set_github_installation_project_id/#{project.ubid}"
    AccessControlEntry.dataset.destroy
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - Forbidden")
    expect(page.status_code).to eq(403)
    expect(page).to have_content "Forbidden"
  end

  it "redirects to user management page if it requires approval" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state&setup_action=request"

    expect(page.title).to eq("Ubicloud - #{project.name} - Users")
    expect(page).to have_flash_notice(/.*awaiting approval from the GitHub organization's administrator.*/)
  end

  it "fails if there is a connection failure when exchanging the oauth code" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_raise(Faraday::ConnectionFailed, "Connection reset by peer")
    expect(Clog).to receive(:emit).with("GitHub callback failed due to failure when attempting to contact GitHub", instance_of(Hash)).and_wrap_original do |m, msg, hash|
      expect(hash[:installation_failed]).to eq({id: 345, account_ubid: user.ubid})
      expect(hash[:exception]).to include(message: "Connection reset by peer", class: "Faraday::ConnectionFailed")
      m.call(msg, hash)
    end

    visit "/github/callback?code=123123&installation_id=345"

    expect(page.title).to eq("Ubicloud - Projects")
    expect(page).to have_flash_error("There was an issue contacting GitHub. Hopefully, this issue is temporary. If this is the first time you've received this error, please try again.")
  end

  it "fails if oauth code is invalid" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("invalid").and_return({})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=invalid&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - GitHub Actions Setup")
    expect(page).to have_flash_error(/^GitHub App installation failed.*/)
  end

  it "fails if installation not found" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: []})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - GitHub Actions Setup")
    expect(page).to have_flash_error(/^GitHub App installation failed.*/)
  end

  it "fails if Octokit::Unauthorized is raised when looking for installation" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_raise(Octokit::Unauthorized)

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - GitHub Actions Setup")
    expect(page).to have_flash_error(/^GitHub App installation failed.*/)
  end

  it "fails if the project is not active" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: [{id: 345, account: {login: "test-user", type: "User"}}]})

    visit "/set_github_installation_project_id/#{project.ubid}"
    suspended_account = Account.create(email: "suspend@example.com", suspended_at: Time.now)
    project.add_account(suspended_account)
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - project-1 Dashboard")
    expect(page).to have_flash_error("GitHub runner integration is not allowed for inactive projects")
  end

  it "creates installation with project from session" do
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: [{id: 345, account: {id: 678, login: "test-user", type: "User"}}]})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page.title).to eq("Ubicloud - Active Runners")
    expect(page).to have_flash_notice("GitHub runner integration is enabled for #{project.name} project.")
    installation = GithubInstallation[installation_id: 345]
    expect(installation.name).to eq("test-user")
    expect(installation.type).to eq("User")
    expect(installation.project_id).to eq(project.id)
    strand = Strand.first(prog: "Github::CheckGithubInstallationFraud")
    expect(strand.stack.first).to eq({"subject_id" => installation.id, "account_id" => user.id, "github_account_id" => 678})
  end

  it "redirects to setup workflow if session has setup flag from before the return path was stored" do
    allow(Config).to receive_messages(omniauth_github_id: "123", stripe_secret_key: "secret_key")
    expect(oauth_client).to receive(:exchange_code_for_token).with("123123").and_return({access_token: "123"})
    expect(adhoc_client).to receive(:get).with("/user/installations").and_return({installations: [{id: 345, account: {login: "test-user", type: "User"}}]})

    visit "/set_github_installation_project_id/#{project.ubid}"
    visit "/set_github_actions_setup"
    visit "/github/callback?code=123123&installation_id=345&state=test-state"

    expect(page).to have_current_path("/?setup=github_actions")
    expect(page.title).to eq("Ubicloud - GitHub Actions Setup")
    expect(page.driver.request.session).not_to include("github_actions_setup")
  end
end

# frozen_string_literal: true

class Clover
  hash_branch("github") do |r|
    r.get web?, "callback" do
      no_authorization_needed
      oauth_code = typecast_params.str("code")
      installation_id = typecast_params.pos_int("installation_id")
      setup_action = typecast_params.str("setup_action")

      unless oauth_code && installation_id
        flash["error"] = "Invalid parameters submitted in GitHub callback"
        r.redirect "/project"
      end

      begin
        code_response = Github.oauth_client.exchange_code_for_token(oauth_code)
      rescue Faraday::ConnectionFailed => ex
        flash["error"] = "There was an issue contacting GitHub. Hopefully, this issue is temporary. If this is the first time you've received this error, please try again."
        Clog.emit("GitHub callback failed due to failure when attempting to contact GitHub", Util.exception_to_hash(ex, into: {installation_failed: {id: installation_id, account_ubid: current_account.ubid}}))
        r.redirect "/project"
      end

      if (installation = GithubInstallation.with_github_installation_id(installation_id))
        @project = installation.project
        authorize("Project:github", installation.project)
        flash["notice"] = "GitHub runner integration is already enabled for #{installation.project.name} project."
        Clog.emit("GitHub installation already exists", {installation_failed: {id: installation_id, account_ubid: current_account.ubid}})
        r.redirect installation, "/runner"
      end

      project_id = session.delete("github_installation_project_id")
      expected_state = session.delete("github_installation_state")
      state = typecast_params.nonempty_str("state")
      state_match = Rack::Utils.secure_compare(expected_state, state) if expected_state && state
      Clog.emit("GitHub callback state check", {github_callback_state: {installation_id:, account_ubid: current_account.ubid, session_state: !expected_state.nil?, github_state: !state.nil?, state_match:}})
      unless (@project = project = current_account.projects_dataset.with_pk(project_id))
        flash["error"] = "You should initiate the GitHub App installation request from the project's GitHub runner integration page."
        Clog.emit("GitHub callback failed due to lack of project in the session", {installation_failed: {id: installation_id, account_ubid: current_account.ubid}})
        r.redirect "/project"
      end

      authorize("Project:github", project)

      if setup_action == "request"
        flash["notice"] = "The GitHub App installation request is awaiting approval from the GitHub organization's administrator. As GitHub will redirect your admin back to the Ubicloud console, the admin needs to have an Ubicloud account with the necessary permissions to finalize the installation. Please invite the admin to your project if they don't have an account yet."
        Clog.emit("GitHub installation initiated by non-admin user", {installation_failed: {id: installation_id, account_ubid: current_account.ubid}})
        r.redirect user_path
      end

      unless (access_token = code_response[:access_token])
        flash["error"] = "GitHub App installation failed. For any questions or assistance, reach out to our team at support@ubicloud.com"
        Clog.emit("GitHub callback failed due to lack of permission", {installation_failed: {id: installation_id, account_ubid: current_account.ubid}})
        r.redirect project, "/github"
      end

      begin
        installation_response = Octokit::Client.new(access_token:).get("/user/installations")[:installations].find { it[:id] == installation_id }
      rescue Octokit::Unauthorized => e
        installation_octokit_error = e
      end

      unless installation_response
        flash["error"] = "GitHub App installation failed. For any questions or assistance, reach out to our team at support@ubicloud.com"
        installation_failed = {id: installation_id, account_ubid: current_account.ubid}
        if installation_octokit_error
          Util.exception_to_hash(installation_octokit_error, into: installation_failed)
        end
        Clog.emit("GitHub callback failed due to lack of installation", {installation_failed:})
        r.redirect project, "/github"
      end

      unless project.active?
        flash["error"] = "GitHub runner integration is not allowed for inactive projects"
        Clog.emit("GitHub callback failed due to inactive project", {installation_failed: {id: installation_id, account_ubid: current_account.ubid}})
        r.redirect project, "/dashboard"
      end

      github_account = installation_response[:account]
      DB.transaction do
        installation = GithubInstallation.create(
          installation_id:,
          name: github_account[:login] || github_account[:name],
          type: github_account[:type],
          project_id: project.id,
        )
        Prog::Github::CheckGithubInstallationFraud.assemble(installation, current_account, github_account[:id])
      end

      flash["notice"] = "GitHub runner integration is enabled for #{project.name} project."
      if (setup_path = session.delete("github_actions_setup_path"))
        r.redirect setup_path
      else
        r.redirect installation, "/runner"
      end
    end
  end
end

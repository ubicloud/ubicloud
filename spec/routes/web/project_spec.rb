# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "project" do
  let(:user) { create_account }
  let(:user2) { create_account("user2@example.com") }

  let(:project) { user.create_project_with_default_policy("project-1") }

  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }

  describe "unauthenticated" do
    it "can not list without login" do
      visit "/project"

      expect(page.title).to eq("Ubicloud - Login")
    end

    it "links to the configured terms of service and privacy policy" do
      expect(Config).to receive(:managed_service).and_return(true).at_least(:once)
      expect(Config).to receive_messages(terms_of_service_url: "https://example.com/terms", privacy_policy_url: "https://example.com/privacy")
      visit "/login"

      expect(page).to have_link("terms of service", href: "https://example.com/terms")
      expect(page).to have_link("privacy policy", href: "https://example.com/privacy")
    end

    it "can not create without login" do
      visit "/project/create"

      expect(page.title).to eq("Ubicloud - Login")
    end
  end

  describe "authenticated with open invitations" do
    it "redirects to projects page on login" do
      project
      new_project = user2.create_project_with_default_policy("project-3")
      new_project.add_invitation(email: user.email, inviter_id: user2.id, policy: "Member", expires_at: Time.now + 1000)
      login(user.email, title_end_with: "Projects")
      expect(page).to have_content "Project Invitations"
    end
  end

  describe "authenticated" do
    before do
      login(user.email)
    end

    describe "list" do
      it "can list no projects" do
        user.remove_all_projects

        visit "/project"
        expect(page.title).to eq("Ubicloud - Projects")

        within ".empty-state" do
          expect(page).to have_content "No projects"

          click_link "Create Project"
        end
        expect(page.title).to eq("Ubicloud - Create Project")
      end

      it "can not list projects when does not invited" do
        project
        new_project = user2.create_project_with_default_policy("project-3")

        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content project.name
        expect(page).to have_no_content new_project.name
      end

      it "can accept invitations to projects and join given subject tag" do
        project
        new_project = user2.create_project_with_default_policy("project-3")
        new_project.add_invitation(email: user.email, inviter_id: user2.id, policy: "Member", expires_at: Time.now + 1000)

        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content "Project Invitations"
        expect(page).to have_content new_project.name
        expect(page).to have_content user2.email
        click_button "Accept"
        expect(page).to have_flash_notice("Accepted invitation to join project")
        expect(user.invitations.count).to eq 0
        expect(new_project.subject_tags_dataset.first(name: "Member").member_ids).to include user.id

        expect(page).to have_no_content "Project Invitations"
        expect(page).to have_content new_project.name
        within("#project-#{new_project.ubid}") { click_link new_project.name }
        expect(page.title).to eq "Ubicloud - project-3 Dashboard"
      end

      it "can accept invitations to projects and not join invalid subject tag" do
        project
        new_project = user2.create_project_with_default_policy("project-3")
        new_project.add_invitation(email: user.email, inviter_id: user2.id, policy: "Member2", expires_at: Time.now + 1000)

        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content "Project Invitations"
        expect(page).to have_content new_project.name
        expect(page).to have_content user2.email
        click_button "Accept"
        expect(page).to have_flash_notice("Accepted invitation to join project")
        expect(user.invitations.count).to eq 0
        expect(new_project.subject_tags_dataset.first(name: "Member").member_ids).not_to include user.id

        expect(page).to have_no_content "Project Invitations"
        expect(page).to have_content new_project.name
        within("#project-#{new_project.ubid}") { click_link new_project.name }
        expect(page.title).to eq "Ubicloud - project-3 Dashboard"
      end

      it "shows error if accepting an invitation to a project where account is already a member" do
        project
        new_project = user2.create_project_with_default_policy("project-3")
        new_project.add_invitation(email: user.email, inviter_id: user2.id, expires_at: Time.now + 1000)
        new_project.add_account(user)

        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content "Project Invitations"
        expect(page).to have_content new_project.name
        click_button "Accept"
        expect(page).to have_flash_error("You are already a member of the project, ignoring invitation")
        expect(user.invitations.count).to eq 0

        expect(page).to have_no_content "Project Invitations"
        expect(page).to have_content new_project.name
        within("#project-#{new_project.ubid}") { click_link new_project.name }
        expect(page.title).to eq "Ubicloud - project-3 Dashboard"
      end

      it "can decline invitations to projects" do
        project
        new_project = user2.create_project_with_default_policy("project-3")
        new_project.add_invitation(email: user.email, inviter_id: user2.id, expires_at: Time.now + 1000)

        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content "Project Invitations"
        expect(page).to have_content new_project.name
        click_button "Decline"
        expect(page).to have_flash_notice("Declined invitation to join project")
        expect(user.invitations.count).to eq 0
        expect(page).to have_no_content "Project Invitations"
        expect(page).to have_no_content new_project.name
      end

      it "can remove self from any project with multiple admins" do
        project.add_account(user2)
        project.subject_tags_dataset[name: "Admin"].add_member(user2.id)

        visit "/project"
        within("#project-#{project.ubid}") { click_button "Remove Access" }
        expect(page).to have_flash_notice("Removed your access to the project")
        expect(page).to have_no_content "project-1"
      end

      it "can remove self from any project with multiple admins, even without authorization" do
        project.add_account(user2)
        project.subject_tags_dataset[name: "Admin"].add_member(user2.id)
        AccessControlEntry.dataset.destroy

        visit "/project"
        within("#project-#{project.ubid}") { click_button "Remove Access" }
        expect(page).to have_flash_notice("Removed your access to the project")
        expect(page).to have_no_content "project-1"
      end

      it "cannot remove self from project where you are the only user" do
        project
        visit "/project"
        within("#project-#{project.ubid}") { click_button "Remove Access" }
        expect(page).to have_flash_error("You can't remove the last user from 'project-1' project. Delete project instead.")
        within("#project-#{project.ubid}") { click_link project.name }
        expect(page.title).to eq "Ubicloud - project-1 Dashboard"
      end

      it "cannot remove self from project where you are the only admin" do
        project.add_account(user2)
        visit "/project"
        within("#project-#{project.ubid}") { click_button "Remove Access" }
        expect(page).to have_flash_error("You can't remove the last admin from 'project-1' project.")
        within("#project-#{project.ubid}") { click_link project.name }
        expect(page.title).to eq "Ubicloud - project-1 Dashboard"
      end

      it "removes invitations for project sent by user when removing user from project" do
        project.add_account(user2)
        project.subject_tags_dataset[name: "Admin"].add_member(user2.id)
        invitation1 = project.add_invitation(email: "user3@example.com", inviter_id: user.id, expires_at: Time.now + 1000)
        invitation2 = project.add_invitation(email: user2.email, inviter_id: user.id, expires_at: Time.now + 1000)

        visit "/project"
        within("#project-#{project.ubid}") { click_button "Remove Access" }
        expect(page).to have_flash_notice("Removed your access to the project")
        expect(page).to have_no_content "project-1"
        expect(invitation1).not_to exist
        expect(invitation2).not_to exist
      end
    end

    describe "default project" do
      it "depends on the account default_project association" do
        project
        visit "/"
        expect(page.title).to eq "Ubicloud - Default Dashboard"

        user.default_project = user.create_project_with_default_policy("project-3")
        visit "/"
        expect(page.title).to eq "Ubicloud - project-3 Dashboard"

        user.default_project = project
        visit "/"
        expect(page.title).to eq "Ubicloud - project-1 Dashboard"
      end

      it "can be updated on project page" do
        project
        visit "/"
        expect(page.title).to eq "Ubicloud - Default Dashboard"

        visit "/project"
        within("#project-#{project.ubid}") { click_button "Set As Default" }
        expect(page).to have_flash_notice("Default project updated")

        visit "/"
        expect(page.title).to eq "Ubicloud - project-1 Dashboard"
      end

      it "shows error if attempting to make invalid project the default" do
        project
        visit "/"
        expect(page.title).to eq "Ubicloud - Default Dashboard"

        visit "/project"
        project.remove_account(user)
        within("#project-#{project.ubid}") { click_button "Set As Default" }
        expect(page).to have_flash_error("Invalid default project selected")

        visit "/"
        expect(page.title).to eq "Ubicloud - Default Dashboard"
      end
    end

    describe "create" do
      it "can create new project" do
        name = "new-project"
        visit "/project/create"

        expect(project.accounts_dataset.count).to eq 1
        expect(page.title).to eq("Ubicloud - Create Project")

        click_button "Create"
        expect(page).to have_flash_error("empty string provided for parameter name")

        fill_in "Name", with: "a" * 65
        click_button "Create"
        expect(page).to have_flash_error("name must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number")

        # Check retains parameter value
        click_button "Create"
        expect(page).to have_flash_error("name must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number")

        fill_in "Name", with: name
        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("Project created")
        expect(page).to have_content name

        project = Project[name:]
        expect(project.accounts_dataset.count).to eq 1
        expect(project.access_control_entries.count).to eq 2
        expect(project.subject_tags.map(&:name).sort).to eq %w[Admin Member].freeze
        expect(user.projects).to include project
        expect(project.usage_alerts_dataset.all).to be_empty
      end

      it "copies spending cutoff of default project to new project" do
        default_project = user.projects_dataset.first(name: "Default")
        user.default_project = default_project
        other_user = create_account("other@example.com", with_project: false)
        UsageAlert.create(project_id: default_project.id, user_id: other_user.id, name: "-", cutoff: true, limit: 500)

        visit "/project/create"
        fill_in "Name", with: "new-project"
        click_button "Create"
        expect(page).to have_flash_notice("Project created with a $500 spending cutoff")

        project = Project[name: "new-project"]
        expect(project.usage_alerts_dataset.all.map { [it.user_id, it.name, it.cutoff, it.limit] }).to eq [[user.id, "-", true, 500]]
        expect(default_project.usage_alerts_dataset.count).to eq 1
      end

      it "does not add spending cutoff to new project if default project does not have spending cutoff" do
        default_project = user.projects_dataset.first(name: "Default")
        user.default_project = default_project
        UsageAlert.create(project_id: default_project.id, user_id: user.id, name: "-", cutoff: false, limit: 500)
        UsageAlert.create(project_id: default_project.id, user_id: user.id, name: "other", cutoff: true, limit: 500)

        visit "/project/create"
        fill_in "Name", with: "new-project"
        click_button "Create"
        expect(page).to have_flash_notice("Project created")

        expect(Project[name: "new-project"].usage_alerts_dataset.all).to be_empty
      end

      it "limits number of projects per account to 10" do
        visit "/project/create"

        (10 - user.projects_dataset.count).times do |i|
          user.create_project_with_default_policy("project-#{i}")
        end

        expect(user.projects_dataset.count).to eq 10
        expect(page.title).to eq("Ubicloud - Create Project")

        fill_in "Name", with: "new-project-10"

        click_button "Create"

        expect(page).to have_flash_error("Project limit exceeded. You can create up to 10 projects. Contact support@ubicloud.com if you need more.")
        expect(page.title).to eq("Ubicloud - Create Project")
        expect(user.projects_dataset.count).to eq 10
      end

      it "uses the project limit of the account" do
        user.update(project_limit: 11)

        (10 - user.projects_dataset.count).times do |i|
          user.create_project_with_default_policy("project-#{i}")
        end

        visit "/project/create"
        fill_in "Name", with: "new-project-10"
        click_button "Create"

        expect(page).to have_flash_notice("Project created")
        expect(user.projects_dataset.count).to eq 11

        visit "/project/create"
        fill_in "Name", with: "new-project-11"
        click_button "Create"

        expect(page).to have_flash_error("Project limit exceeded. You can create up to 11 projects. Contact support@ubicloud.com if you need more.")
        expect(page.title).to eq("Ubicloud - Create Project")
        expect(user.projects_dataset.count).to eq 11
      end
    end

    describe "dashboard" do
      it "links to the documentation at Config.docs_url" do
        expect(Config).to receive(:docs_url).and_return("https://docs.example.com").at_least(:once)
        visit "#{project.path}/dashboard"

        expect(page).to have_link(href: "https://docs.example.com")
        expect(page).to have_link(href: "https://docs.example.com/about/support")
        expect(page).to have_link(href: "https://docs.example.com/overview?ref=console")
        expect(page).to have_link(href: "https://docs.example.com/changelog?ref=console")
        expect(page.html).not_to include("ubicloud.com/docs")
      end

      it "can view project dashboard always" do
        visit "#{project_wo_permissions.path}/dashboard"

        expect(page.title).to eq("Ubicloud - #{project_wo_permissions.name} Dashboard")
        expect(page).to have_content project_wo_permissions.name
      end

      it "returns not found when user isn't added to project" do
        new_project = Project.create(name: "new-project")
        visit "#{new_project.path}/dashboard"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end

      it "not show on sidebar when does not have permissions" do
        visit "#{project_wo_permissions.path}/dashboard"

        within "#desktop-menu" do
          expect { click_link "Users" }.to raise_error Capybara::ElementNotFound
          expect { click_link "Access Policy" }.to raise_error Capybara::ElementNotFound
          expect { click_link "Billing" }.to raise_error Capybara::ElementNotFound
          expect { click_link "Settings" }.to raise_error Capybara::ElementNotFound
        end
      end

      it "shows content when user has permissions" do
        visit "#{project.path}/dashboard"

        within "#tiles" do
          expect(page).to have_content "Virtual Machines"
          expect(page).to have_content "Databases"
          expect(page).to have_content "Load Balancers"
          expect(page).to have_content "Kubernetes Clusters"
          if Config.github_app_name
            expect(page).to have_content "GitHub Runners"
          else
            expect(page).to have_no_content "GitHub Runners"
          end
          expect(page).to have_content "Users"
        end

        within "#cards" do
          expect(page).to have_content "Create Virtual Machine"
          if Config.github_app_name
            expect(page).to have_content "Use GitHub Runners"
          else
            expect(page).to have_no_content "GitHub Runners"
          end
          expect(page).to have_content "Create Managed Database"
          expect(page).to have_content "Add User to Project"
          expect(page).to have_content "Create Kubernetes Cluster"
          expect(page).to have_content "Load Balance Your Traffic"
          expect(page).to have_content "Create Access Token"
          expect(page).to have_content "Documentation"
          expect(page).to have_content "Get Support"
        end
      end

      it "does not show content when user does not have permissions" do
        visit "#{project_wo_permissions.path}/dashboard"

        within "#tiles" do
          expect(page).to have_no_content "Virtual Machines"
          expect(page).to have_no_content "Databases"
          expect(page).to have_no_content "Load Balancers"
          expect(page).to have_no_content "Firewalls"
          expect(page).to have_no_content "GitHub Runners"
          expect(page).to have_no_content "Users"
        end

        within "#cards" do
          expect(page).to have_no_content "Create Virtual Machine"
          expect(page).to have_no_content "Use GitHub Runners"
          expect(page).to have_no_content "Create Managed Database"
          expect(page).to have_no_content "Add User to Project"
          expect(page).to have_no_content "Distribute Your Traffic"
          expect(page).to have_no_content "Create Access Token"
          expect(page).to have_content "Documentation"
          expect(page).to have_content "Get Support"
        end
      end
    end

    describe "details" do
      it "can show project details" do
        project.add_quota(quota_id: ProjectQuota.default_quotas["VmVCpu"]["id"], value: 0)
        visit "/project"

        expect(page.title).to eq("Ubicloud - Projects")
        expect(page).to have_content project.name

        find("#project-#{project.ubid}").click_link project.name

        expect(page.title).to eq("Ubicloud - #{project.name} Dashboard")
        expect(page).to have_content project.name

        find_by_id("desktop-menu").click_link "Settings"

        expect(page.title).to eq("Ubicloud - #{project.name}")
        %w[VmVCpu PostgresVCpu KubernetesVCpu MachineImageVersion].freeze.each do |resource_type|
          expect(page).to have_content(resource_type)
        end
        expect(page).to have_no_content "GithubRunnerVCpu"
        expect(page).to have_content "You can think of our runner concurrency limits as soft limits."
        expect(page).to have_no_content "company email"
      end

      it "shows runner quotas when project has limited reputation" do
        project.update(reputation: "limited")
        visit project.path

        expect(page).to have_content "GithubRunnerVCpu"
        expect(page).to have_content "GithubRunnerVCpuArm"
        expect(page).to have_no_content "soft limits"
        expect(page).to have_content "we recommend updating your account email to your company email address"
        expect(page).to have_link "updating your account email", href: "/account/change-login"
      end

      it "shows runner quotas when project has hard runner concurrency limit" do
        project.set_ff_hard_runner_concurrency_limit(true)
        visit project.path

        expect(page).to have_content "GithubRunnerVCpu"
        expect(page).to have_content "GithubRunnerVCpuArm"
        expect(page).to have_no_content "soft limits"
        expect(page).to have_no_content "company email"
      end

      it "raises forbidden when does not have permissions" do
        project_wo_permissions
        visit "/project/#{project_wo_permissions.ubid}"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "raises not found when project not exists" do
        visit "/project/08s56d4kaj94xsmrnf5v5m3mav"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end

      it "can update the project name" do
        new_name = "New-Project-Name"
        visit project.path

        fill_in "name", with: ""
        click_button "Save"
        expect(page).to have_flash_error("empty string provided for parameter name")

        fill_in "name", with: "a" * 65
        click_button "Save"
        expect(page).to have_flash_error("name must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number")

        # Check retains parameter value
        click_button "Save"
        expect(page).to have_flash_error("name must be less than 64 characters and only include ASCII letters, numbers, and dashes, and must start and end with an ASCII letter or number")

        fill_in "name", with: new_name
        click_button "Save"

        expect(page).to have_content new_name
        expect(project.reload.name).to eq(new_name)
      end

      it "can not update the project name when does not have permissions" do
        visit project_wo_permissions.path

        expect { click_button "Save" }.to raise_error Capybara::ElementNotFound
      end
    end

    describe "users" do
      let(:inviter_id) { Account.create(email: "inviter@example.com").id }

      it "can show project users" do
        visit project.path

        within "#desktop-menu" do
          click_link "Users"
        end

        expect(page.title).to eq("Ubicloud - #{project.name} - Users")
        expect(page).to have_content user.email
      end

      it "raises forbidden when does not have Project:user permissions" do
        project_wo_permissions
        visit "#{project_wo_permissions.path}/user"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"

        project
        AccessControlEntry.dataset.destroy
        visit "#{project.path}/user"
        expect(page.status_code).to eq(403)

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        page.refresh
        expect(page.title).to eq("Ubicloud - project-1 - Users")
      end

      it "requires Project:user permissions to invite users, and SubjectTag:add to add to policies" do
        visit "#{project.path}/user"
        AccessControlEntry.dataset.destroy
        fill_in "Email", with: user2.email
        select "Admin", from: "policy"
        click_button "Invite"
        expect(page.status_code).to eq(403)
        expect(Mail::TestMailer.deliveries.length).to eq 0

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"])
        visit "#{project.path}/user"
        fill_in "Email", with: user2.email
        select "Admin", from: "policy"
        click_button "Invite"
        expect(ProjectInvitation.count).to eq 1
        expect(Mail::TestMailer.deliveries.length).to eq 1
      end

      it "can invite existing user to project with a default policy" do
        visit "#{project.path}/user"

        expect(page).to have_content user.email
        expect(page).to have_no_content user2.email

        subject_tag = project.subject_tags.first
        expect(ProjectInvitation.count).to eq 0
        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil

        fill_in "Email", with: user2.email
        select "Admin", from: "policy"
        click_button "Invite"

        expect(page).to have_content user.email
        expect(page).to have_content user2.email
        expect(ProjectInvitation.count).to eq 1
        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil
        expect(Mail::TestMailer.deliveries.length).to eq 1
      end

      it "handles case when attempting to add user to project when they already have access" do
        visit "#{project.path}/user"

        expect(page).to have_content user.email
        expect(page).to have_no_content user2.email

        subject_tag = project.subject_tags.first
        expect(ProjectInvitation.count).to eq 0
        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil

        fill_in "Email", with: user2.email
        select "Admin", from: "policy"
        click_button "Invite"
        expect(page).to have_flash_notice("Invitation sent successfully to 'user2@example.com'.")

        project.add_account(user2)
        fill_in "Email", with: user2.email
        select "Admin", from: "policy"
        click_button "Invite"
        expect(page).to have_flash_error("The requested user already has access to this project")

        expect(page).to have_content user.email
        expect(page).to have_content user2.email
        expect(ProjectInvitation.count).to eq 1
        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil
        expect(Mail::TestMailer.deliveries.length).to eq 1
      end

      it "can only add existing invited user to subject tag if SubjectTag:add permissions are allowed for it" do
        allowed = SubjectTag.create(project_id: project.id, name: "Allowed")
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])

        visit "#{project.path}/user"
        fill_in "Email", with: user2.email
        select "Allowed", from: "policy"
        click_button "Invite"

        expect(page).to have_flash_error("You don't have permission to invite users with this subject tag.")

        page.refresh
        fill_in "Email", with: user2.email
        select "No access", from: "policy"
        click_button "Invite"

        expect(page).to have_content user.email
        expect(page).to have_content user2.email
        expect(ProjectInvitation.count).to eq 1
        expect(Mail::TestMailer.deliveries.length).to eq 1
        expect(allowed.member_ids).to be_empty
      end

      it "can invite existing user to project without a default policy" do
        visit "#{project.path}/user"

        subject_tag = project.subject_tags.first
        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil

        fill_in "Email", with: user2.email
        select "No access", from: "policy"
        click_button "Invite"

        expect(DB[:applied_subject_tag].first(tag_id: subject_tag.id, subject_id: user2.id)).to be_nil
        expect(page).to have_content user2.email
        expect(Mail::TestMailer.deliveries.length).to eq 1
      end

      it "can only set subject tag for new invited user if SubjectTag:add permissions are allowed for it" do
        allowed = SubjectTag.create(project_id: project.id, name: "Allowed")
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])

        visit "#{project.path}/user"
        fill_in "Email", with: user2.email
        select "Allowed", from: "policy"
        click_button "Invite"

        expect(page).to have_flash_error("You don't have permission to invite users with this subject tag.")

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"], object_id: allowed.id)

        visit "#{project.path}/user"
        new_email = "newUpper@example.com"
        expect(page).to have_content user.email

        fill_in "Email", with: new_email
        select "No access", from: "policy"
        click_button "Invite"

        expect(page).to have_flash_notice("Invitation sent successfully to 'newUpper@example.com'.")
        expect(page).to have_content user.email
        expect(page).to have_content new_email
        expect(page).to have_content "Invitation sent successfully to '#{new_email}'."
        expect(Mail::TestMailer.deliveries.length).to eq 1
        expect(ProjectInvitation.where(email: new_email, policy: nil).count).to eq 1
      end

      it "can invite non-existent user to project" do
        visit "#{project.path}/user"
        new_email = "newUpper@example.com"
        expect(page).to have_content user.email

        fill_in "Email", with: new_email
        select "Admin", from: "policy"
        click_button "Invite"

        expect(page).to have_content user.email
        expect(page).to have_content new_email
        expect(page).to have_flash_notice(/Invitation sent successfully to '#{new_email}'.*/)
        expect(page).to have_select("invitation_policies[#{new_email}]", selected: "Admin")
        expect(Mail::TestMailer.deliveries.length).to eq 1
        expect(ProjectInvitation.where(email: new_email).count).to eq 1

        fill_in "Email", with: new_email.downcase
        click_button "Invite"

        expect(page).to have_flash_error("'#{new_email.downcase}' already invited to join the project.")
      end

      it "requires Project:user permissions to remove users from project" do
        user2.add_project(project)
        visit "#{project.path}/user"
        AccessControlEntry.dataset.destroy
        within("#user-#{user2.ubid}") do
          click_button "Remove"
        end
        expect(page.status_code).to eq 403

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        visit "#{project.path}/user"
        within("#user-#{user2.ubid}") do
          click_button "Remove"
        end
        expect(page).to have_flash_notice("Removed #{user2.email} from #{project.name}")
      end

      it "can remove user from project" do
        user2.add_project(project)
        project.subject_tags_dataset.first(name: "Admin").add_subject(user2.id)
        AccessControlEntry.create(project_id: project.id, subject_id: user2.id)

        visit "#{project.path}/user"

        expect(page).to have_content user.email
        expect(page).to have_content user2.email

        within("#user-#{user2.ubid}") do
          click_button "Remove"
        end
        expect(page).to have_flash_notice("Removed #{user2.email} from #{project.name}")

        user2.add_project(project)
        page.refresh
        project.remove_account(user2)

        DB.transaction(rollback: :always) do
          DB[:account_password_hashes].where(id: user2.id).delete
          user2.destroy
          within("#user-#{user2.ubid}") do
            click_button "Remove"
          end
          expect(page.status_code).to eq(404)
        end

        visit "#{project.path}/user"
        expect(page).to have_content user.email
        expect(page).to have_no_content user2.email
        expect(DB[:applied_subject_tag].where(tag_id: project.subject_tags_dataset.first(name: "Admin").id, subject_id: user2.id).all).to be_empty
        expect(AccessControlEntry.where(project_id: project.id, subject_id: user2.id).all).to be_empty
      end

      it "requires Project:user permissions to remove invited users from project" do
        invited_email = "invited@example.com"
        project.add_invitation(email: invited_email, inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)
        visit "#{project.path}/user"
        AccessControlEntry.dataset.destroy
        within("#invitation-#{invited_email.gsub(/\W+/, "")}") do
          click_button "Remove"
        end
        expect(page.status_code).to eq 403

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        visit "#{project.path}/user"
        within("#invitation-#{invited_email.gsub(/\W+/, "")}") do
          click_button "Remove"
        end
        expect(page).to have_flash_notice("Invitation for '#{invited_email}' is removed successfully.")
      end

      it "can remove invited user from project" do
        invited_email = "invited@example.com"
        project.add_invitation(email: invited_email, inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)

        visit "#{project.path}/user"
        expect(page).to have_content invited_email

        within("#invitation-#{invited_email.gsub(/\W+/, "")}") do
          click_button "Remove"
        end
        expect(page).to have_flash_notice("Invitation for '#{invited_email}' is removed successfully.")

        visit "#{project.path}/user"
        expect(page).to have_no_content invited_email
        expect { find "#invitation-#{invited_email.gsub(/\W+/, "")} .delete-btn" }.to raise_error Capybara::ElementNotFound
      end

      it "requires Project:user permissions to update default policy of invited user, and SubjectTag:add for access to subject tag" do
        invited_email = "invited@example.com"
        project.add_invitation(email: invited_email, inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)
        visit "#{project.path}/user"
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])
        within "form#managed-policy" do
          select "Admin", from: "invitation_policies[#{invited_email}]"
          click_button "Update"
        end
        expect(page.status_code).to eq 403

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"])
        visit "#{project.path}/user"
        within "form#managed-policy" do
          select "Admin", from: "invitation_policies[#{invited_email}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members added to Admin")
      end

      it "can update default policy of invited user" do
        invited_email = "invited@example.com"

        project.add_invitation(email: invited_email, policy: "Member", inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)
        inv2 = project.add_invitation(email: "invited2@example.com", policy: "Member", inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)

        visit "#{project.path}/user"

        inv2.destroy
        expect(page).to have_select("invitation_policies[#{invited_email}]", selected: "Member")
        within "form#managed-policy" do
          select "Admin", from: "invitation_policies[#{invited_email}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members added to Admin, 1 members removed from Member")
        expect(page).to have_select("invitation_policies[#{invited_email}]", selected: "Admin")
      end

      it "can only update default policy of invited user if new policy is allowed subject tag" do
        allowed = SubjectTag.create(project_id: project.id, name: "Allowed")
        to_be_removed = SubjectTag.create(project_id: project.id, name: "ToBeRemoved")
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"], object_id: allowed.id)
        ace = AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"], object_id: to_be_removed.id)

        invited_email = "invited@example.com"
        project.add_invitation(email: invited_email, policy: "Allowed", inviter_id:, expires_at: Time.now + 7 * 24 * 60 * 60)

        visit "#{project.path}/user"

        within "form#managed-policy" do
          click_button "Update"
        end

        within "form#managed-policy" do
          select "ToBeRemoved", from: "invitation_policies[#{invited_email}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("No change in user policies")
        expect(page).to have_flash_error("You don't have permission to remove invitation from 'Allowed' tag")
        expect(page).to have_select("invitation_policies[#{invited_email}]", selected: "Allowed")

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:remove"], object_id: allowed.id)
        within "form#managed-policy" do
          select "ToBeRemoved", from: "invitation_policies[#{invited_email}]"
          ace.destroy
          click_button "Update"
        end
        expect(page).to have_flash_notice("No change in user policies")
        expect(page).to have_flash_error("You don't have permission to add invitation to 'ToBeRemoved' tag")
        expect(page).to have_select("invitation_policies[#{invited_email}]", selected: "Allowed")

        within "form#managed-policy" do
          select "No access", from: "invitation_policies[#{invited_email}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members removed from Allowed")
        expect(page).to have_select("invitation_policies[#{invited_email}]", selected: nil)
      end

      it "can update default policy of existing user" do
        tag1 = SubjectTag.create(project_id: project.id, name: "FirstTag")
        tag2 = SubjectTag.create(project_id: project.id, name: "SecondTag")
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:user"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:view"])
        ace = AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"], object_id: tag1.id)
        remove_ace = AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:remove"], object_id: tag1.id)
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:add"], object_id: tag2.id)
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:remove"], object_id: tag2.id)

        user2.add_project(project)
        tag1.add_subject(user2.id)

        visit "#{project.path}/user"

        admin_tag = project.subject_tags_dataset.first(name: "Admin")
        within "form#managed-policy" do
          select "SecondTag", from: "user_policies[#{user2.ubid}]"
          admin_tag.add_subject(user2.id)
          click_button "Update"
        end
        expect(page).to have_flash_notice("No change in user policies")
        expect(page).to have_flash_error("Cannot change the policy for user, as they are in multiple subject tags")
        expect(page.find_by_id("user-#{user2.ubid}")).to have_content "Admin, FirstTag"
        admin_tag.remove_members(user2.id)

        page.refresh
        DB.transaction(rollback: :always) do
          within "form#managed-policy" do
            select "SecondTag", from: "user_policies[#{user2.ubid}]"
            user2.remove_project(project)
            click_button "Update"
          end
          expect(page).to have_flash_notice("No change in user policies")
          expect(page).to have_flash_error("Cannot change the policy for user, as they are not associated to project")
        end

        page.refresh
        remove_ace.destroy
        within "form#managed-policy" do
          select "SecondTag", from: "user_policies[#{user2.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("No change in user policies")
        expect(page).to have_flash_error("You don't have permission to remove members from 'FirstTag' tag")
        noremove = page.find_by_id("user-#{user2.ubid}-noremove")
        expect(noremove["title"]).to eq "You cannot change the policy for this user"
        expect(noremove.text).to eq "FirstTag"

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:remove"], object_id: tag1.id)
        page.refresh
        within "form#managed-policy" do
          select "SecondTag", from: "user_policies[#{user2.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members added to SecondTag, 1 members removed from FirstTag")
        expect(page).to have_select("user_policies[#{user2.ubid}]", selected: "SecondTag")

        within "form#managed-policy" do
          select "FirstTag", from: "user_policies[#{user2.ubid}]"
          ace.destroy
          click_button "Update"
        end
        expect(page).to have_flash_notice("No change in user policies")
        expect(page).to have_flash_error("You don't have permission to add members to 'FirstTag' tag")
        expect(page).to have_select("user_policies[#{user2.ubid}]", selected: "SecondTag")

        within "form#managed-policy" do
          select "No access", from: "user_policies[#{user2.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members removed from SecondTag")
        expect(page).to have_select("user_policies[#{user2.ubid}]", selected: nil)

        within "form#managed-policy" do
          select "SecondTag", from: "user_policies[#{user2.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_notice("1 members added to SecondTag")
        expect(page).to have_select("user_policies[#{user2.ubid}]", selected: "SecondTag")

        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["SubjectTag:remove"], object_id: admin_tag.id)
        page.refresh
        expect(page).to have_select("user_policies[#{user.ubid}]", selected: "Admin")
        within "form#managed-policy" do
          select "No access", from: "user_policies[#{user.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_error("The project must have at least one admin.")

        mst = SubjectTag.create(project_id: project.id, name: "Empty")
        admin_tag.add_member(mst.id)
        within "form#managed-policy" do
          select "No access", from: "user_policies[#{user.ubid}]"
          click_button "Update"
        end
        expect(page).to have_flash_error("The project must have at least one admin.")
      end

      it "can not have more than 50 pending invitations" do
        visit "#{project.path}/user"

        ProjectInvitation.import([:project_id, :email, :inviter_id, :expires_at], Array.new(50) { [project.id, "a#{it}@example.com", user.id, Time.utc(2100)] })
        fill_in "Email", with: "new@example.com"
        click_button "Invite"

        expect(page).to have_no_content "new@example.com"
        expect(page).to have_flash_error("You can't have more than 50 pending invitations.")
      end

      it "raises bad request when it's the last user" do
        user
        visit "#{project.path}/user"

        within("#user-#{user.ubid}") do
          click_button "Remove"
        end
        expect(page).to have_flash_error("You can't remove the last user from 'project-1' project. Delete project instead.")

        visit "#{project.path}/user"
        expect(page).to have_content user.email
      end

      it "raises not found when user not exists" do
        visit "#{project.path}/user/08s56d4kaj94xsmrnf5v5m3mav"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "audit log" do
      def insert_audit_log(project_id: project.id, subject_id: user.id, object_ids: [], action: "create", ubid_type: "vm", at: Sequel::CURRENT_TIMESTAMP, id: Sequel::DEFAULT)
        DB[:audit_log].returning(:id).insert(
          id:,
          at:,
          ubid_type:,
          action:,
          project_id:,
          subject_id:,
          object_ids: Sequel.pg_array(object_ids, :uuid),
        ).first[:id]
      end

      def audit_log_content
        page.all("#audit-log-table td:not(:first-child):not(:only-child)").map(&:text)
      end

      it "can list audit log entries" do
        insert_audit_log

        visit project.path
        click_link "View Audit Logs"

        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq ["vm/create", user.ubid, ""]
      end

      it "audit log entries won't show links to objects not related to project" do
        insert_audit_log(project_id: Project.create(name: "other").id)

        visit project.path
        click_link "View Audit Logs"

        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq []
      end

      it "can filter by action" do
        insert_audit_log(id: UBID.to_uuid("a106ef80v8e24ph9c69pmeb61n"))
        insert_audit_log(action: "destroy", id: UBID.to_uuid("a106ef80wfg22j4aer4gxm2hz0"))
        insert_audit_log(ubid_type: "ps", at: Date.today - 2, id: UBID.to_uuid("a105kqam7xvy3j7symz7j9xwc2"))

        visit "#{project.path}/audit-log"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/destroy", user.ubid, "",
          "ps/create", user.ubid, "",
        ]

        fill_in "Action", with: "vm"
        click_button "Search"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/destroy", user.ubid, "",
        ]

        fill_in "Action", with: "create"
        click_button "Search"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "ps/create", user.ubid, "",
        ]

        click_link "vm/create"
        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq ["vm/create", user.ubid, ""]

        visit "#{project.path}/audit-log?limit=2"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/destroy", user.ubid, "",
        ]

        click_link "Next Page"
        expect(audit_log_content).to eq ["ps/create", user.ubid, ""]

        visit "#{project.path}/audit-log?limit=1"
        expect(audit_log_content).to eq ["vm/create", user.ubid, ""]

        click_link "Next Page"
        expect(audit_log_content).to eq ["vm/destroy", user.ubid, ""]

        click_link "Next Page"
        expect(audit_log_content).to eq ["ps/create", user.ubid, ""]

        visit "#{project.path}/audit-log?limit=1&action=create"
        expect(audit_log_content).to eq ["vm/create", user.ubid, ""]

        click_link "Next Page"
        expect(audit_log_content).to eq ["ps/create", user.ubid, ""]

        visit "#{project.path}/audit-log?limit=a"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/destroy", user.ubid, "",
          "ps/create", user.ubid, "",
        ]
      end

      it "can filter by subject UBID" do
        other_account_ubid = Account.generate_ubid
        user.update(name: "Test User")
        insert_audit_log(object_ids: [user.id])
        insert_audit_log(subject_id: other_account_ubid.to_uuid)

        visit "#{project.path}/audit-log"
        fill_in "Account", with: user.ubid
        click_button "Search"
        expect(audit_log_content).to eq ["vm/create", "Test User", user.ubid]

        fill_in "Account", with: user.name
        click_button "Search"
        expect(audit_log_content).to eq ["vm/create", "Test User", user.ubid]

        fill_in "Account", with: user.email
        click_button "Search"
        expect(audit_log_content).to eq ["vm/create", "Test User", user.ubid]

        click_link "Test User"
        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq ["vm/create", "Test User", user.ubid]

        click_link user.ubid
        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq ["vm/create", "Test User", user.ubid]

        fill_in "Account", with: "NoMatch"
        click_button "Search"
        expect(audit_log_content).to eq []
      end

      it "can filter by object UBID" do
        vm = Prog::Vm::Nexus.assemble("k y", project.id, name: "vm-test").subject
        vm2 = Prog::Vm::Nexus.assemble("t y", project.id, name: "vm-test2").subject
        insert_audit_log(object_ids: [vm.id])
        insert_audit_log(object_ids: [vm2.id])

        visit "#{project.path}/audit-log"
        fill_in "Object", with: vm.ubid
        click_button "Search"
        expect(audit_log_content).to eq ["vm/create", user.ubid, "vm-test (View)"]

        click_link "vm-test"
        expect(page.title).to eq("Ubicloud - project-1 - Audit Log")
        expect(audit_log_content).to eq ["vm/create", user.ubid, "vm-test (View)"]

        click_link "View"
        expect(page.title).to eq("Ubicloud - vm-test")

        st = SubjectTag.create(name: "st-test", project_id: project.id)
        insert_audit_log(object_ids: [st.id], ubid_type: "st")
        visit "#{project.path}/audit-log"
        fill_in "Object", with: st.ubid
        click_button "Search"
        expect(audit_log_content).to eq ["st/create", user.ubid, "st-test (View)"]
        click_link "View"
        expect(page.title).to eq("Ubicloud - project-1 - st-test")

        expect(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "UbicloudKubernetesService").id).at_least(:once)
        cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(
          name: "myk8s",
          project_id: project.id,
          location_id: Location::HETZNER_FSN1_ID,
        ).subject

        nodepool = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
          name: "kn-test",
          node_count: 2,
          kubernetes_cluster_id: cluster.id,
        ).subject

        insert_audit_log(ubid_type: "kn", object_ids: [nodepool.id])
        visit "#{project.path}/audit-log"
        fill_in "Object", with: nodepool.ubid
        click_button "Search"
        expect(audit_log_content).to eq ["kn/create", user.ubid, "kn-test (View)"]
        click_link "View"
        expect(page.title).to eq("Ubicloud - kn-test")
      end

      it "can filter by date, including correct pagination at same timestamp" do
        other_account_ubid = Account.generate_ubid
        date = Date.today
        old_date = date << 3
        al_ubid1 = UBID.generate_from_time("a1", Time.now - 10)
        al_ubid2 = UBID.generate_from_time("a1", Time.now)
        insert_audit_log(at: old_date, id: al_ubid1.to_uuid)
        insert_audit_log(at: old_date, subject_id: other_account_ubid.to_uuid, id: al_ubid2.to_uuid)
        insert_audit_log(action: "destroy")
        insert_audit_log(at: old_date << 3)

        visit "#{project.path}/audit-log"
        expect(audit_log_content).to eq ["vm/destroy", user.ubid, ""]

        fill_in "3 Months Prior To", with: (date << 1).strftime("%F")
        click_button "Search"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/create", other_account_ubid.to_s, "",
        ]

        visit(page.current_url + "&limit=1")
        expect(audit_log_content).to eq ["vm/create", user.ubid, ""]

        click_link "Next Page"
        expect(audit_log_content).to eq ["vm/create", other_account_ubid.to_s, ""]

        url = page.current_url
        visit(url.sub(/pagination_key=\d+/, "pagination_key=1746082800"))
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
        ]

        url = page.current_url
        visit(url.sub(/pagination_key=\d+/, "pagination_key=a"))
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
        ]

        visit(url[0...-1])
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
        ]

        fill_in "3 Months Prior To", with: date.strftime("%F")
        click_button "Search"
        expect(audit_log_content).to eq ["vm/destroy", user.ubid, ""]

        click_link "Prior 3 Months"
        expect(audit_log_content).to eq [
          "vm/create", user.ubid, "",
          "vm/create", other_account_ubid.to_s, "",
        ]

        fill_in "3 Months Prior To", with: "2026-03-aa"
        click_button "Search"
        expect(audit_log_content).to eq []
        expect(page).to have_content "No matching audit log entries in date range"

        fill_in "3 Months Prior To", with: (date - 105).strftime("%F")
        click_button "Search"
        expect(audit_log_content).to eq []
        expect(page).to have_content "No matching audit log entries in date range"

        fill_in "3 Months Prior To", with: (date + 105).strftime("%F")
        click_button "Search"
        expect(audit_log_content).to eq []
        expect(page).to have_content "No matching audit log entries in date range"
      end

      it "shows empty state when no entries" do
        visit "#{project.path}/audit-log"

        expect(audit_log_content).to eq []
      end

      it "can not view audit log without permission" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:view"])

        visit "#{project_wo_permissions.path}/audit-log"

        expect(page.status_code).to eq(403)
      end
    end

    describe "delete" do
      it "can delete project" do
        visit project.path

        click_button "Delete"
        expect(page).to have_flash_notice("Project deleted")

        expect(Project[project.id].visible).to be_falsey
        expect(DB[:access_tag].where(project_id: project.id).count).to eq(0)
        expect(AccessControlEntry.where(project_id: project.id).count).to eq(0)
        expect(SubjectTag.where(project_id: project.id).count).to eq(0)
      end

      it "can delete project when it has GithubInstallation" do
        GithubInstallation.create(name: "unique-gh-install", installation_id: 999, type: "User", project_id: project.id)
        visit project.path
        click_button "Delete"
        expect(page).to have_flash_notice("Project deleted")
        expect(project.reload.visible).to be false
      end

      it "can not delete project when it has resources" do
        Prog::Vm::Nexus.assemble("k y", project.id, name: "vm1")

        visit project.path

        click_button "Delete"
        expect(page).to have_flash_error("'project-1' project has some resources. Delete all related resources first.")

        visit "/project"

        expect(page).to have_content project.name
      end

      it "can not delete project when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:view"])

        visit project_wo_permissions.path
        expect(page.title).to eq "Ubicloud - project-2"

        expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
      end
    end
  end
end

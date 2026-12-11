# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe UsageAlert do
  let(:project) { Project.create(name: "project1") }
  let(:user) { Account.create(email: "user@example.com", name: "User1") }

  it "trigger sends email and updates last_triggered_at" do
    limit = 100
    alert = described_class.create(project_id: project.id, user_id: user.id, name: "alert1", limit:)

    expect(Util).to receive(:send_email).with("user@example.com", "Usage alert is triggered for project project1",
      greeting: "Hello User1,",
      body: ["The usage alert, alert1, you set for project project1 (id: #{project.ubid}) has been triggered.",
        "Current cost: $110.0",
        "Please note that this alert is only for informational purposes and no action is taken automatically."],
      button_title: "See usage",
      button_link: "#{Config.base_url}#{project.path}/billing")
    alert.trigger(limit + 10)
    expect(alert.reload.last_triggered_at).to be_within(60).of(Time.now)
    expect(project.reload.cutoff_at).to be_nil
  end

  it "trigger for spending cutoff sends email, sets project cutoff_at, and updates last_triggered_at" do
    limit = 100
    user.add_project(project)
    AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Project:billing"])
    alert = described_class.create(project_id: project.id, user_id: user.id, name: "cutoff", limit:, cutoff: true)

    expect(Util).to receive(:send_email).with([user.email], "Spending cutoff for project project1",
      greeting: "Hello,",
      body: ["The spending cutoff for project project1 (id: #{project.ubid}) has been triggered.",
        "Current cost: $110.0",
        "New resource creation will no longer be allowed this month unless you increase or remove the spending cutoff. You can do so on the project's billing page, using the button below."],
      button_title: "See usage",
      button_link: "#{Config.base_url}#{project.path}/billing")
    expect(project.cutoff_at).to be_nil
    alert.trigger(limit + 10)
    expect(project.reload.cutoff_at).to be_within(60).of(Time.now)
    expect(alert.reload.last_triggered_at).to be_within(60).of(Time.now)
  end

  it "trigger does nothing unless the stored limit is still below the cost" do
    alert = described_class.create(project_id: project.id, user_id: user.id, name: "cutoff", limit: 100, cutoff: true)
    last_triggered_at = alert.last_triggered_at

    expect(Util).not_to receive(:send_email)

    alert.this.update(limit: 110)
    alert.trigger(110)
    expect(project.reload.cutoff_at).to be_nil
    expect(alert.reload.last_triggered_at).to eq last_triggered_at

    alert.this.delete(force: true)
    alert.trigger(110)
    expect(project.reload.cutoff_at).to be_nil
  end

  it "sends the spending cutoff email to accounts with billing permission" do
    admin_tag = SubjectTag.create(project_id: project.id, name: "Admin")
    admin_tag.add_subject(user.id)
    other_admin = Account.create(email: "other-admin@example.com", name: "User2")
    admin_tag.add_subject(other_admin.id)
    AccessControlEntry.create(project_id: project.id, subject_id: admin_tag.id)

    member_tag = SubjectTag.create(project_id: project.id, name: "Member")
    member = Account.create(email: "member@example.com", name: "User3")
    member_tag.add_subject(member.id)
    AccessControlEntry.create(project_id: project.id, subject_id: member_tag.id, action_id: ActionTag::MEMBER_ID)

    alert = described_class.create(project_id: project.id, user_id: user.id, name: "cutoff", limit: 100, cutoff: true)

    expect(Util).to receive(:send_email).with(contain_exactly(user.email, other_admin.email), "Spending cutoff for project project1",
      greeting: "Hello,",
      body: ["The spending cutoff for project project1 (id: #{project.ubid}) has been triggered.",
        "Current cost: $110.0",
        "New resource creation will no longer be allowed this month unless you increase or remove the spending cutoff. You can do so on the project's billing page, using the button below."],
      button_title: "See usage",
      button_link: "#{Config.base_url}#{project.path}/billing")

    alert.trigger(110)
    expect(project.reload.cutoff_at).to be_within(60).of(Time.now)
  end

  it "allows only one spending cutoff per project" do
    other_user = Account.create(email: "other@example.com", name: "User2")
    described_class.create(project_id: project.id, user_id: user.id, name: "-", cutoff: true, limit: 100)

    expect {
      described_class.create(project_id: project.id, user_id: other_user.id, name: "-", cutoff: true, limit: 200)
    }.to raise_error(Sequel::ValidationFailed, "project_id is already taken")

    second_project = Project.create(name: "project2")
    expect(described_class.create(project_id: second_project.id, user_id: other_user.id, name: "-", cutoff: true, limit: 200)).to be_a(described_class)
  end
end

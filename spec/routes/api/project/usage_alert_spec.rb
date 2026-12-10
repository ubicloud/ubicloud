# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "usage alert" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  before do
    login_api
  end

  it "returns 403 when user lacks billing permission" do
    project
    AccessControlEntry.dataset.destroy
    AccessControlEntry.create(project_id: project.id, subject_id: @pat.id, action_id: ActionType::NAME_MAP["Project:view"])

    get "/project/#{project.ubid}/usage-alert"

    expect(last_response).to have_api_error(403, "Sorry, you don't have permission to continue with this request.")
  end

  it "lists usage alerts of the project" do
    alert_b = UsageAlert.create(project_id: project.id, user_id: user.id, name: "b", limit: 100)
    alert_a = UsageAlert.create(project_id: project.id, user_id: user.id, name: "a", limit: 50)
    UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 500, cutoff: true)
    other_project = user.create_project_with_default_policy("project-2")
    UsageAlert.create(project_id: other_project.id, user_id: user.id, name: "c", limit: 200)

    get "/project/#{project.ubid}/usage-alert"

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq("items" => [
      {"id" => alert_a.ubid, "name" => "a", "limit" => 50, "email" => user.email},
      {"id" => alert_b.ubid, "name" => "b", "limit" => 100, "email" => user.email},
    ])
  end

  it "creates a usage alert" do
    post "/project/#{project.ubid}/usage-alert", {name: "alert-3", limit: 200}.to_json

    expect(last_response.status).to eq(200)
    usage_alert = UsageAlert.first(project_id: project.id)
    expect(JSON.parse(last_response.body)).to eq(
      "id" => usage_alert.ubid,
      "name" => "alert-3",
      "limit" => 200,
      "email" => user.email,
    )
    expect(usage_alert.user_id).to eq(user.id)
    expect(usage_alert.cutoff).to be false
  end

  it "returns 400 when the name is empty" do
    post "/project/#{project.ubid}/usage-alert", {name: "", limit: 200}.to_json

    expect(last_response).to have_api_error(400, "empty string provided for parameter name")
  end

  it "returns 400 when the name is already taken" do
    post "/project/#{project.ubid}/usage-alert", {name: "alert-3", limit: 200}.to_json
    post "/project/#{project.ubid}/usage-alert", {name: "alert-3", limit: 200}.to_json

    expect(last_response).to have_api_error(400, "project_id and user_id and name is already taken")
  end

  it "deletes a usage alert" do
    own_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "own", limit: 100)
    other_project = user.create_project_with_default_policy("project-2")
    other_alert = UsageAlert.create(project_id: other_project.id, user_id: user.id, name: "other", limit: 200)

    delete "/project/#{project.ubid}/usage-alert/#{other_alert.ubid}"
    expect(last_response.status).to eq(204)
    expect(other_alert).to exist

    delete "/project/#{project.ubid}/usage-alert/#{own_alert.ubid}"
    expect(last_response.status).to eq(204)
    expect(own_alert).not_to exist
  end

  it "deletes a usage alert with a legacy id" do
    legacy_alert = UsageAlert.create_with_id(UBID.generate(UBID::TYPE_ETC).to_uuid, project_id: project.id, user_id: user.id, name: "legacy", limit: 100)

    delete "/project/#{project.ubid}/usage-alert/#{legacy_alert.ubid}"

    expect(last_response.status).to eq(204)
    expect(legacy_alert).not_to exist
  end

  it "does not delete the spending cutoff through the usage alert route" do
    cutoff = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true)

    delete "/project/#{project.ubid}/usage-alert/#{cutoff.ubid}"

    expect(last_response.status).to eq(204)
    expect(cutoff).to exist
  end

  it "returns the spending cutoff when none is set" do
    get "/project/#{project.ubid}/usage-alert/cutoff"

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq("limit" => nil, "cutoff_at" => nil)
  end

  it "returns the spending cutoff and the cutoff time" do
    UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true)
    cutoff_at = Time.now.round
    project.update(cutoff_at:)

    get "/project/#{project.ubid}/usage-alert/cutoff"

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq("limit" => 100, "cutoff_at" => cutoff_at.utc.iso8601)
  end

  it "creates the spending cutoff" do
    post "/project/#{project.ubid}/usage-alert/cutoff", {limit: 300}.to_json

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq("limit" => 300, "cutoff_at" => nil)
    expect(project.usage_alerts_dataset.where(cutoff: true).select_map([:name, :user_id, :limit])).to eq([["-", user.id, 300]])
  end

  it "clears the project cutoff when increasing the spending cutoff above current usage" do
    cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true, last_triggered_at: Time.now)
    project.update(cutoff_at: Time.now)

    post "/project/#{project.ubid}/usage-alert/cutoff", {limit: 200}.to_json

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq("limit" => 200, "cutoff_at" => nil)
    expect(project.reload.cutoff_at).to be_nil
    now = Time.now.utc
    expect(cutoff_alert.reload.last_triggered_at).to be < Time.utc(now.year, now.month)
  end

  it "returns 400 for a non-positive spending cutoff" do
    cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true)

    post "/project/#{project.ubid}/usage-alert/cutoff", {limit: 0}.to_json

    expect(last_response).to have_api_error(400, "Value must be an integer greater than 0 for parameter limit")
    expect(cutoff_alert).to exist
    expect(cutoff_alert.reload.limit).to eq(100)
  end

  it "deletes the spending cutoff" do
    cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true)
    project.update(cutoff_at: Time.now)

    delete "/project/#{project.ubid}/usage-alert/cutoff"

    expect(last_response.status).to eq(204)
    expect(cutoff_alert).not_to exist
    expect(project.reload.cutoff_at).to be_nil
  end

  it "deletes the spending cutoff when none is set" do
    delete "/project/#{project.ubid}/usage-alert/cutoff"

    expect(last_response.status).to eq(204)
  end
end

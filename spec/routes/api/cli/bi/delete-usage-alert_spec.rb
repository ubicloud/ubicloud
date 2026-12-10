# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli bi delete-usage-alert" do
  it "deletes a usage alert with a legacy id" do
    usage_alert = UsageAlert.create_with_id(UBID.generate(UBID::TYPE_ETC).to_uuid, project_id: @project.id, user_id: @account.id, name: "test-alert", limit: 100)

    expect(cli(%W[bi delete-usage-alert #{usage_alert.ubid}])).to eq "Usage alert, if it existed, has been deleted\n"
    expect(usage_alert).not_to exist
  end
end

# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli bi add-usage-alert" do
  it "creates a usage alert" do
    expect(UsageAlert.count).to eq 0

    body = cli(%w[bi add-usage-alert my-alert 100])

    expect(UsageAlert.count).to eq 1
    usage_alert = UsageAlert.first
    expect(body).to eq "Usage alert created with id: #{usage_alert.ubid}\n"
    expect(@project.usage_alerts_dataset.select_map([:name, :limit, :user_id, :cutoff])).to eq [["my-alert", 100, @account.id, false]]
  end
end

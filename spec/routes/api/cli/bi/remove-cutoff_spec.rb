# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli bi remove-cutoff" do
  it "removes the spending cutoff" do
    usage_alert = UsageAlert.create(project_id: @project.id, user_id: @account.id, name: "-", limit: 100, cutoff: true)
    @project.update(cutoff_at: Time.now)

    expect(cli(%w[bi remove-cutoff])).to eq "Spending cutoff, if it existed, has been removed\n"
    expect(usage_alert).not_to exist
    expect(@project.reload.cutoff_at).to be_nil
  end
end

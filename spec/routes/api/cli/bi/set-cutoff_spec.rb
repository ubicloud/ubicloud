# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli bi set-cutoff" do
  it "sets the spending cutoff" do
    expect(cli(%w[bi set-cutoff 300])).to eq "Spending cutoff set to $300\n"
    expect(@project.usage_alerts_dataset.where(cutoff: true).select_map([:name, :user_id, :limit])).to eq [["-", @account.id, 300]]
  end
end

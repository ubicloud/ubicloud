# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PrivateLinkServiceGcpResource" do
  include AdminModelSpecHelper

  before do
    @instance = create_private_link_service_gcp_resource
    admin_account_setup_and_login
  end

  it "displays the PrivateLinkServiceGcpResource instance page correctly" do
    click_link "PrivateLinkServiceGcpResource"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PrivateLinkServiceGcpResource"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PrivateLinkServiceGcpResource #{@instance.ubid}"
    expect(page).to have_content @instance.forwarding_rule_name
  end
end

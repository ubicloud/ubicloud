# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresResourcePool" do
  include AdminModelSpecHelper

  before do
    @instance = create_postgres_resource_pool(project: Project.create(name: "test-project"))
    admin_account_setup_and_login
  end

  it "displays the PostgresResourcePool instance page correctly" do
    click_link "PostgresResourcePool"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresResourcePool"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresResourcePool #{@instance.ubid}"
  end
end

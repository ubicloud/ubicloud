# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "postgres-pool" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:location) { Location[name: "us-east-1", project_id: nil] }
  let(:pool) { create_postgres_resource_pool(project:, size: 2) }

  it "cannot list without login" do
    visit "#{project.path}/postgres-pool"
    expect(page.title).to eq("Ubicloud - Login")
  end

  describe "authenticated" do
    before do
      login(user.email)
      project.set_ff_postgres_warm_pool(true)
      allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
    end

    it "is not available without the feature flag" do
      project.set_ff_postgres_warm_pool(false)
      visit "#{project.path}/postgres"
      expect(page).to have_no_content("Pools")

      visit "#{project.path}/postgres-pool"
      expect(page.status_code).to eq(404)

      visit "#{project.path}#{pool.path}"
      expect(page.status_code).to eq(404)
    end

    it "can navigate to the empty pool list from the database list" do
      visit "#{project.path}/postgres"
      click_link "Pools"
      expect(page.title).to eq("Ubicloud - PostgreSQL Pools")
      expect(page).to have_content("No PostgreSQL pools")

      click_link "Create PostgreSQL Pool"
      expect(page.title).to eq("Ubicloud - Create PostgreSQL Pool")
    end

    def make_member
      SubjectTag.first(project_id: project.id, name: "Admin").remove_members([user.id])
      SubjectTag.first(project_id: project.id, name: "Member").add_members([user.id])
    end

    it "lets a member view pools but not create or change them" do
      make_member

      visit "#{project.path}/postgres-pool/create"
      expect(page.status_code).to eq(403)

      visit "#{project.path}/postgres-pool"
      expect(page).to have_content("You don't have permission to create PostgreSQL pools.")
      expect(page).to have_no_link("Create PostgreSQL Pool")

      pool
      page.refresh
      expect(page).to have_css("#pool-#{pool.ubid}")
      expect(page).to have_no_link("Create PostgreSQL Pool")
      expect(page).to have_no_button("Update")
      expect(page).to have_no_button("Delete")
    end

    it "can create a pool" do
      LocationAz.create(location_id: location.id, az: "a", zone_id: "use1-az6")
      visit "#{project.path}/postgres-pool/create"
      choose option: location.ubid
      choose option: "m8gd"
      choose option: "m8gd.large"
      choose option: "17"
      fill_in "Number of databases", with: "2"
      click_button "Create"

      expect(page).to have_flash_notice("PostgreSQL pool created")
      expect(page.title).to eq("Ubicloud - PostgreSQL Pools")
      created = PostgresResourcePool.first
      expect(created.values.slice(:project_id, :location_id, :vm_size, :version, :size)).to eq(project_id: project.id, location_id: location.id, vm_size: "m8gd.large", version: "17", size: 2)
      expect(page).to have_css("#pool-#{created.ubid}")
      expect(page).to have_link("Create PostgreSQL Pool")
    end

    it "does not create a pool for a member" do
      visit "#{project.path}/postgres-pool/create"
      choose option: location.ubid
      choose option: "m8gd"
      choose option: "m8gd.large"
      fill_in "Number of databases", with: "2"

      make_member
      click_button "Create"
      expect(page.status_code).to eq(403)
      expect(PostgresResourcePool.count).to eq(0)
    end

    it "does not create a pool in a location of another project" do
      visit "#{project.path}/postgres-pool/create"
      choose option: location.ubid
      choose option: "m8gd"
      choose option: "m8gd.large"
      choose option: "17"
      fill_in "Number of databases", with: "2"

      location.update(project_id: Project.create(name: "other").id)
      click_button "Create"
      expect(page.status_code).to eq(404)
      expect(PostgresResourcePool.count).to eq(0)
    end

    it "shows the create form again when the pool is larger than the quota" do
      LocationAz.create(location_id: location.id, az: "a", zone_id: "use1-az6")
      ProjectQuota.create(project_id: project.id, quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 4)
      visit "#{project.path}/postgres-pool/create"
      choose option: location.ubid
      choose option: "m8gd"
      choose option: "m8gd.large"
      fill_in "Number of databases", with: "3"
      click_button "Create"

      expect(page).to have_flash_error("Validation failed for following fields: size")
      expect(page.title).to eq("Ubicloud - Create PostgreSQL Pool")
      expect(PostgresResourcePool.count).to eq(0)
    end

    it "can change the size of a pool" do
      pool
      visit "#{project.path}/postgres-pool"
      within("#pool-#{pool.ubid}") do
        find_field("size").set("3")
        click_button "Update"
      end

      expect(page).to have_flash_notice("PostgreSQL pool size updated")
      expect(pool.reload.size).to eq(3)
      expect(find("#pool-#{pool.ubid} input[name=size]").value).to eq("3")
    end

    it "shows the pool list again when the new size is larger than the quota" do
      ProjectQuota.create(project_id: project.id, quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 4)
      pool
      visit "#{project.path}/postgres-pool"
      within("#pool-#{pool.ubid}") do
        find_field("size").set("3")
        click_button "Update"
      end

      expect(page).to have_flash_error("Validation failed for following fields: size")
      expect(page.title).to eq("Ubicloud - PostgreSQL Pools")
      expect(pool.reload.size).to eq(2)
    end

    it "can delete a pool" do
      pool
      visit "#{project.path}/postgres-pool"
      within("#pool-#{pool.ubid}") { click_button "Delete" }

      expect(page).to have_flash_notice("PostgreSQL pool is being deleted")
      expect(Semaphore.where(strand_id: pool.id, name: "destroy").count).to eq(1)
    end

    it "marks pooled databases in the database list and can show only the databases of a pool" do
      pooled = create_pooled_postgres_resource(pool)
      claimed = create_pooled_postgres_resource(pool).update(pool_id: nil, name: "claimed-db")

      visit "#{project.path}/postgres"
      expect(page).to have_css("#pg-#{pooled.ubid}", text: "In pool")
      expect(page).to have_css("#pg-#{claimed.ubid}")
      expect(page).to have_no_css("#pg-#{claimed.ubid}", text: "In pool")

      visit "#{project.path}/postgres-pool"
      click_link "1 ready, 0 provisioning"
      expect(page.title).to eq("Ubicloud - PostgreSQL Databases")
      expect(page).to have_css("#pg-#{pooled.ubid}")
      expect(page).to have_no_css("#pg-#{claimed.ubid}")
    end
  end
end

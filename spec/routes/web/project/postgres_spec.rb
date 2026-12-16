# frozen_string_literal: true

require_relative "../spec_helper"
require "aws-sdk-s3"

RSpec.describe Clover, "postgres" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }

  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-with-permission",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      target_version: "16",
    ).subject
  end

  let(:pg_wo_permission) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project_wo_permissions.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-without-permission",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      target_version: "16",
    ).subject
  end

  describe "unauthenticated" do
    it "cannot list without login" do
      visit "/postgres"

      expect(page.title).to eq("Ubicloud - Login")
    end

    it "cannot create without login" do
      visit "/postgres/create"

      expect(page.title).to eq("Ubicloud - Login")
    end
  end

  describe "authenticated" do
    let(:postgres_project) { Project.create(name: "default") }

    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
      login(user.email)

      client = instance_double(Minio::Client, list_objects: [])
      allow(Minio::Client).to receive(:new).and_return(client)

      vmc = instance_double(VictoriaMetrics::Client, query_range: [nil])
      allow(VictoriaMetricsResource).to receive(:client_for_project).and_return(vmc)
    end

    describe "list" do
      it "offers to create a database when there are none" do
        visit "#{project.path}/postgres"

        expect(page.title).to eq("Ubicloud - PostgreSQL Databases")
        expect(page).to have_content "No PostgreSQL databases"

        click_link "Create PostgreSQL Database"
        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
      end

      it "offers to create a database next to the list" do
        pg
        visit "#{project.path}/postgres"

        click_link "Create PostgreSQL Database"
        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
      end

      it "can list only the postgres databases which has permissions to" do
        pg
        pg_wo_permission
        visit "#{project.path}/postgres"

        expect(page.title).to eq("Ubicloud - PostgreSQL Databases")
        expect(page).to have_content pg.name
        expect(page).to have_no_content pg_wo_permission.name
      end

      it "can list PostgreSQL databases with parents" do
        pg
        pg.update(parent_id: pg_wo_permission.id)
        visit "#{project.path}/postgres"

        expect(page).to have_content pg_wo_permission.name
      end

      it "shows the creation time on the list page" do
        pg
        visit "#{project.path}/postgres"

        expect(page).to have_content pg.created_at.utc.strftime("%b %d, %Y")
      end
    end

    describe "create" do
      it "can create new PostgreSQL database" do
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(PostgresResource.count).to eq(1)
        expect(PostgresResource.first.project_id).to eq(project.id)
      end

      it "can create a PostgreSQL database with a private subnet IPv4 range" do
        visit "#{project.path}/postgres/create"
        fill_in "Name", with: "new-pg-db"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE
        find("summary", text: "Private IPv4 range").click
        fill_in "private_subnet_ipv4_range", with: "172.17.0.0/20"
        click_button "Create"

        expect(page).to have_flash_notice("'new-pg-db' will be ready in a few minutes")
        expect(PostgresResource.first.private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "shows an error for an invalid private subnet IPv4 range" do
        visit "#{project.path}/postgres/create"
        fill_in "Name", with: "new-pg-db"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE
        find("summary", text: "Private IPv4 range").click
        fill_in "private_subnet_ipv4_range", with: "172.17.0.0/27"
        click_button "Create"

        expect(page).to have_flash_error("Validation failed for following fields: private_subnet_ipv4_range")
        expect(page).to have_content "/27 is too small. Use /16 to /26."
        expect(page).to have_css("details[open]")
        expect(page).to have_css("input[name=private_subnet_ipv4_range][aria-label='Private IPv4 range']")
        expect(PostgresResource.count).to eq(0)
      end

      it "prices n2d storage from the family's own rate on the create page" do
        project.set_ff_enable_n2d_highmem(true)
        project.set_ff_visible_postgres_locations(["gcp-us-central1"])
        visit "#{project.path}/postgres/create"

        rate = BillingRate.from_resource_properties("PostgresStorage", "standard-n2d-highmem", "gcp-us-central1")
        expect(page.html).to include("$#{"%.2f" % (3000 * rate["unit_price"].to_f * 60 * 672)}/mo")
      end

      it "cannot create new PostgreSQL database if project has hit spending cutoff" do
        cutoff_project(project)
        visit "#{project.path}/postgres/create"

        fill_in "Name", with: "new-pg-db"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE

        click_button "Create"

        expect_cutoff_redirect(project)
        expect(PostgresResource.count).to eq(0)
      end

      it "can create new PostgreSQL database in a custom AWS region" do
        project.set_ff_private_locations(true)
        private_location = create_private_location(project:)
        # Delete public locations that would show in the form
        loc_ids = [Location::HETZNER_FSN1_ID, Location::LEASEWEB_WDC02_ID]
        ps_ids = PrivateSubnet.where(location_id: loc_ids).select_map(:id)
        LoadBalancer.where(private_subnet_id: ps_ids).destroy
        PrivateSubnet.where(id: ps_ids).destroy
        Firewall.where(location_id: loc_ids).destroy
        PostgresTimeline.where(location_id: loc_ids).destroy
        Location.where(id: loc_ids).destroy
        # Delete seeded aws-us-west-2 location to avoid display_name conflict
        Location.where(display_name: "aws-us-west-2", project_id: nil).destroy

        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: private_location.ubid
        choose option: "m8gd.large"
        choose option: PostgresResource::HaType::NONE
        choose option: "118"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(PostgresResource.count).to eq(1)
        pg = PostgresResource.first
        expect(pg.project_id).to eq(project.id)
        expect(pg.target_storage_size_gib).to eq(118)
      end

      it "pre-selects the default version rather than the newest one offered" do
        visit "#{project.path}/postgres/create"

        checked = all("input[name=version]", visible: :all).select(&:checked?).map { |input| input.value }
        expect(checked).to eq([PostgresResource.default_version])
      end

      it "can specify an init script when creating new PostgreSQL database" do
        project.set_ff_postgres_init_script(true)
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE
        fill_in "Initialization Script", with: "sudo whoami"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(PostgresResource.count).to eq(1)
        expect(PostgresResource.first.project_id).to eq(project.id)
        expect(PostgresResource.first.init_script.init_script).to eq("sudo whoami")
      end

      it "can create new PostgreSQL database without firewall rules" do
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE
        choose "No access yet No firewall rules"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' will be ready in a few minutes")
        expect(PostgresResource.count).to eq(1)
        pg = PostgresResource.first
        expect(pg.project_id).to eq(project.id)
        expect(pg.pg_firewall_rules_dataset.count).to eq(0)
      end

      it "handles errors when creating new PostgreSQL database" do
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-60"
        choose option: PostgresResource::HaType::NONE

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        expect(page).to have_flash_error("Validation failed for following fields: storage_size")
        expect(page).to have_content("Invalid storage size. Available options: 1024, 2048, 4096")
        expect(PostgresResource.count).to eq(0)
      end

      it "cannot create new PostgreSQL database with invalid location" do
        visit "#{project.path}/postgres/create"
        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        name = "new-pg-db"
        fill_in "Name", with: name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-60"
        choose option: PostgresResource::HaType::NONE
        loc_id = Location::HETZNER_FSN1_ID
        ps_ids = PrivateSubnet.where(location_id: loc_id).select_map(:id)
        LoadBalancer.where(private_subnet_id: ps_ids).destroy
        PrivateSubnet.where(id: ps_ids).destroy
        Firewall.where(location_id: loc_id).destroy
        PostgresTimeline.where(location_id: loc_id).destroy
        Location[loc_id].destroy

        click_button "Create"
        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        expect(page).to have_flash_error("Validation failed for following fields: location")
      end

      it "can not create PostgreSQL database with same name" do
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")

        fill_in "Name", with: pg.name
        choose option: Location::HETZNER_FSN1_UBID
        choose option: "standard-2"
        choose option: PostgresResource::HaType::NONE

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")
        expect(page).to have_flash_error("project_id and location_id and name is already taken")
      end

      it "can not select invisible location" do
        visit "#{project.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Create PostgreSQL Database")

        expect { choose option: "github-runners" }.to raise_error Capybara::ElementNotFound
      end

      it "can not create PostgreSQL database in a project when does not have permissions" do
        project_wo_permissions
        visit "#{project_wo_permissions.path}/postgres/create"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "cannot create when location not exist" do
        visit "#{project.path}/location/not-exist-location/postgres/create"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "show" do
      it "can show PostgreSQL database details" do
        pg
        visit "#{project.path}/postgres"

        expect(page.title).to eq("Ubicloud - PostgreSQL Databases")
        expect(page).to have_content pg.name

        click_link pg.name, href: "#{project.path}#{pg.path}/overview"

        expect(page.title).to eq("Ubicloud - #{pg.name}")
        expect(page).to have_content pg.name
      end

      it "shows up on customer private subnet vms page" do
        visit "#{project.path}/location/#{pg.display_location}/private-subnet/#{pg.private_subnet.ubid}/vms"
        expect(page.title).to eq "Ubicloud - #{pg.ubid}-subnet"
        expect(page.all("#private-subnet-nics h3").map(&:text)).to eq ["Attached VMs", "Other Attached Resources"]
        expect(page.all("#private-subnet-nics td").map(&:text)).to eq ["No VM attached", "PostgreSQL Database", pg.name, pg.ubid]
        click_link pg.name
        expect(page.title).to eq "Ubicloud - #{pg.name}"
      end

      it "can show PostgreSQL database details even when no subpage is specified" do
        pg
        visit "#{project.path}#{pg.path}"

        expect(page.title).to eq("Ubicloud - #{pg.name}")
        expect(page).to have_content pg.name
      end

      it "can show disk usage details" do
        pg

        vmc = instance_double(VictoriaMetrics::Client, query_range: [{"values" => [[Time.now.utc.to_i, "50"]]}])
        expect(VictoriaMetricsResource).to receive(:client_for_project).and_return(vmc)

        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content "64.0 GB is used (50.0%)"
      end

      it "annotates the CPU subtext when the representative is on a fallback type" do
        pg.update(target_vm_size: "r8gd.large")
        pg.representative_server.incr_ignore_instance_size_mismatch
        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content("Fallback from r8gd.large")
      end

      it "does not annotate the CPU subtext when the representative is on its intended type" do
        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_no_content("Fallback from")
      end

      it "shows the disk usage in red if usage is high" do
        pg

        vmc = instance_double(VictoriaMetrics::Client, query_range: [{"values" => [[Time.now.utc.to_i, "90"]]}])
        expect(VictoriaMetricsResource).to receive(:client_for_project).and_return(vmc)

        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_css("span.text-red-600", text: "115.2 GB is used (90.0%)")
      end

      it "shows total disk if there is no VictoriaMetricsResource" do
        pg

        expect(VictoriaMetricsResource).to receive(:client_for_project).at_least(:once).and_return(nil)

        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content "128 GB"
      end

      it "shows AZ id for AWS PostgreSQL instance" do
        AwsInstance.create_with_id(pg.representative_server.vm, instance_id: "i-0123456789abcdefg", az_id: "usw2-az2")

        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content "usw2-az2 (AWS)"
      end

      it "shows the creation time on the overview page" do
        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content "Created #{pg.created_at.utc.strftime("%b %d, %Y")}"
        expect(page).to have_content pg.created_at.utc.strftime("%H:%M UTC")
      end

      it "shows total disk if VictoriaMetricsResource is not accessible" do
        pg

        vmc = instance_double(VictoriaMetrics::Client)
        expect(vmc).to receive(:query_range).and_raise(Excon::Error::Socket)
        expect(VictoriaMetricsResource).to receive(:client_for_project).and_return(vmc)

        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_content "128 GB"
      end

      it "can show basic metrics on overview page" do
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/overview"
        expect(page).to have_css(".metric-chart")
      end

      it "shows connection information if the resource is running" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "test-ps").subject
        expect(Config).to receive(:postgres_service_hostname).and_return("pg.ubicloud.com").at_least(:once)
        DnsZone.create(project_id: Config.postgres_service_project_id, name: Config.postgres_service_hostname)
        pg.update(hostname_version: "v2")
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/connection"
        expect(page).to have_no_content "No connection information available"
        expect(page).to have_no_content "Use Private DNS?"
        password = pg.superuser_password
        expect(page.all(".connection-info-box div[data-content]").map { it["data-content"] }).to eq [
          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=5432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require\nPGCHANNELBINDING=require",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 5432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require\nchannel_binding: require",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?user=postgres&password=#{password}&ssl=true&channelBinding=require",

          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=6432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 6432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?user=postgres&password=#{password}&ssl=true",
        ]

        # Show private DNS information if private subnet is connected to anything
        pg.private_subnet.connect_subnet(ps)
        page.refresh
        expect(page).to have_content "Use Private DNS?"
        expect(page.all(".connection-info-box div[data-content]").map { it["data-content"] }).to eq [
          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=5432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require\nPGCHANNELBINDING=require",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 5432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require\nchannel_binding: require",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?user=postgres&password=#{password}&ssl=true&channelBinding=require",

          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=6432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 6432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?user=postgres&password=#{password}&ssl=true",

          "postgresql://postgres:#{password}@private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require",
          "psql 'postgresql://postgres:#{password}@private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require'",
          "PGHOST=private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=5432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require\nPGCHANNELBINDING=require",
          "host: private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 5432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require\nchannel_binding: require",
          "jdbc:postgresql://private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:5432/postgres?user=postgres&password=#{password}&ssl=true&channelBinding=require",

          "postgresql://postgres:#{password}@private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require",
          "psql 'postgresql://postgres:#{password}@private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?sslmode=require'",
          "PGHOST=private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nPGPORT=6432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=require",
          "host: private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com\nport: 6432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: require",
          "jdbc:postgresql://private.pg-with-permission.#{pg.ubid}.pg.ubicloud.com:6432/postgres?user=postgres&password=#{password}&ssl=true",
        ]

        # Show correct information for hostname version v3 with publicly signed certificates
        pg.update(hostname_version: "v3")
        expect(Config).to receive(:acme_email).and_return("acme@example.com").at_least(:once)
        DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
        page.refresh
        expect(page).to have_content "Use Private DNS?"
        expect(page.all(".connection-info-box div[data-content]").map { it["data-content"] }).to eq [
          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.app\nPGPORT=5432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=verify-full\nPGCHANNELBINDING=require\nPGSSLROOTCERT=system",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.app\nport: 5432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: verify-full\nchannel_binding: require\nsslrootcert: system",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.app:5432/postgres?user=postgres&password=#{password}&ssl=true&channelBinding=require",

          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.app:6432/postgres?sslmode=verify-full&sslrootcert=system",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.pg.ubicloud.app:6432/postgres?sslmode=verify-full&sslrootcert=system'",
          "PGHOST=pg-with-permission.#{pg.ubid}.pg.ubicloud.app\nPGPORT=6432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=verify-full\nPGSSLROOTCERT=system",
          "host: pg-with-permission.#{pg.ubid}.pg.ubicloud.app\nport: 6432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: verify-full\nsslrootcert: system",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.pg.ubicloud.app:6432/postgres?user=postgres&password=#{password}&ssl=true",

          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system'",
          "PGHOST=pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app\nPGPORT=5432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=verify-full\nPGCHANNELBINDING=require\nPGSSLROOTCERT=system",
          "host: pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app\nport: 5432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: verify-full\nchannel_binding: require\nsslrootcert: system",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:5432/postgres?user=postgres&password=#{password}&ssl=true&channelBinding=require",

          "postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:6432/postgres?sslmode=verify-full&sslrootcert=system",
          "psql 'postgresql://postgres:#{password}@pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:6432/postgres?sslmode=verify-full&sslrootcert=system'",
          "PGHOST=pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app\nPGPORT=6432\nPGUSER=postgres\nPGPASSWORD=#{password}\nPGDATABASE=postgres\nPGSSLMODE=verify-full\nPGSSLROOTCERT=system",
          "host: pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app\nport: 6432\nuser: postgres\npassword: #{password}\ndatabase: postgres\nsslmode: verify-full\nsslrootcert: system",
          "jdbc:postgresql://pg-with-permission.#{pg.ubid}.private.pg.ubicloud.app:6432/postgres?user=postgres&password=#{password}&ssl=true",
        ]
      end

      it "does not show connection information if the resource is creating" do
        pg.strand.update(label: "wait_servers")
        visit "#{project.path}#{pg.path}/connection"
        expect(page).to have_content "No connection information available"
        expect(page.all(".connection-info-box div[data-content]").to_a).to eq []
      end

      it "shows 404 for invalid pages for read replicas" do
        pg
        pg.update(parent_id: pg_wo_permission.id)
        visit "#{project.path}#{pg.path}/resize"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
      end

      it "does not show delete or edit options without the appropriate permissions" do
        pg
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc)

        visit "#{project.path}#{pg.path}/read-replica"
        expect(page).to have_css(".pg-read-replica-create-btn")

        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content "Danger Zone"

        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])

        visit "#{project.path}#{pg.path}/read-replica"
        expect(page).to have_no_css(".pg-read-replica-create-btn")

        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_no_content "Danger Zone"
      end

      it "allows creating new initialization script when feature flag is enabled" do
        project.set_ff_postgres_init_script(true)
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content "Initialization Script"
        fill_in "init_script", with: "sudo whoami"

        click_button "Update"

        pg.reload
        expect(pg.init_script.init_script).to eq("sudo whoami")
      end

      it "allows updating initialization script when feature flag is enabled" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")
        project.set_ff_postgres_init_script(true)
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content "Initialization Script"
        fill_in "init_script", with: "sudo ls"

        click_button "Update"

        pg.reload
        expect(pg.init_script.init_script).to eq("sudo ls")
      end

      it "shows an initialization script that contains non-ASCII characters" do
        PostgresInitScript.create_with_id(pg, init_script: "echo 'héllo wörld'")
        project.set_ff_postgres_init_script(true)
        visit "#{project.path}#{pg.path}/settings"

        expect(page.status_code).to eq(200)
        expect(page).to have_field("init_script", with: "echo 'héllo wörld'")
      end

      it "raises forbidden when does not have permissions" do
        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/overview"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "raises not found when PostgreSQL database not exists" do
        visit "#{project.path}/location/eu-central-h1/postgres/08s56d4kaj94xsmrnf5v5m3mav/overview"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end

      it "can update PostgreSQL instance size configuration" do
        # Low disk usage, so that no storage option is disabled for not
        # holding the data in use.
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 5, observed_at: Time.now)
        visit "#{project.path}#{pg.path}/resize"

        choose option: "standard-8"
        choose option: 64
        click_button "Update"
        expect(page).to have_flash_error("Validation failed for following fields: storage_size")

        choose option: 256
        click_button "Update"

        pg.reload
        expect(pg.target_vm_size).to eq("standard-8")
        expect(pg.target_storage_size_gib).to eq(256)
      end

      it "cannot update PostgreSQL instance size configuration if project has hit spending cutoff" do
        visit "#{project.path}#{pg.path}/resize"
        cutoff_project(project)

        choose option: "standard-8"
        click_button "Update"

        expect_cutoff_redirect(project)
        expect(pg.reload.target_vm_size).to eq("standard-2")
      end

      it "disables the storage sizes that cannot hold the data in use" do
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 60, observed_at: Time.now)
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content "76.8 GB of 128 GB is used"
        expect(page).to have_content "Too small for 76.8 GB used"
        expect(page).to have_css("label.form_size_standard-2.option-unavailable input[value='64'][disabled]")
        expect(page).to have_no_css("label.form_size_standard-2.option-unavailable input[value='128']")
      end

      it "disables the smaller storage sizes when the disk usage is unknown" do
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content "Current disk usage is unavailable"
        expect(page).to have_css("label.form_size_standard-2.option-unavailable input[value='64'][disabled]")
        # The reason is the same for every size, so it is not repeated per card.
        expect(page).to have_no_content "Too small for"
      end

      it "shows the maintenance window in the resize failover steps" do
        pg.update(maintenance_window_start_at: 22, maintenance_window_days_bitmask: PostgresResource.maintenance_window_days_mask(["mon", "thu"]))
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content "Wait for the maintenance window"
        expect(page).to have_content "Mon, Thu, 22:00 - 00:00 (UTC)"
      end

      it "links to the settings page when resizing without a maintenance window" do
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content "No maintenance window"
        expect(page).to have_link "Set a maintenance window", href: "#{project.path}#{pg.path}/settings"
      end

      it "shows fallback information on the resize page" do
        pg.update(target_vm_size: "standard-4")
        pg.representative_server.incr_ignore_instance_size_mismatch
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content("Fallback from standard-4")
        expect(page).to have_no_content("Resizing to")
      end

      it "shows pending resize and high disk usage on the resize page" do
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 90, observed_at: Time.now)
        pg.update(target_vm_size: "standard-4", target_storage_size_gib: 256)
        visit "#{project.path}#{pg.path}/resize"

        expect(page).to have_content("Resizing to standard-4")
        expect(page).to have_content("Resizing to 256 GB")
        expect(page).to have_css("span.text-red-600", text: "115.2 GB is used (90%)")
      end

      it "can update PostgreSQL high availability" do
        visit "#{project.path}#{pg.path}"
        click_link "High Availability"

        choose option: "sync"
        click_button "Update"

        pg.reload
        expect(pg.ha_type).to eq("sync")
      end

      it "can restore PostgreSQL database" do
        create_minio_cluster_for_blob_storage
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        visit "#{project.path}#{pg.path}/backup-restore"
        expect(page).to have_content "Fork PostgreSQL database"
        fill_in "#{pg.name}-fork", with: "restored-server"
        click_button "Fork"
        expect(page.title).to eq("Ubicloud - pg-with-permission")
        expect(page).to have_flash_error("empty string provided for parameter restore_target")

        fill_in "Target Time (UTC)", with: restore_target.strftime("%Y-%m-%d %H:%M"), visible: :all
        click_button "Fork"
        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - restored-server")
        expect(page).to have_flash_notice("'restored-server' will be ready in a few minutes")
      end

      it "cannot restore PostgreSQL database if project has hit spending cutoff" do
        create_minio_cluster_for_blob_storage
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        visit "#{project.path}#{pg.path}/backup-restore"
        cutoff_project(project)
        fill_in "#{pg.name}-fork", with: "restored-server"
        fill_in "Target Time (UTC)", with: restore_target.strftime("%Y-%m-%d %H:%M"), visible: :all
        click_button "Fork"

        expect_cutoff_redirect(project)
        expect(PostgresResource[name: "restored-server"]).to be_nil
      end

      it "shows proper message when there is no backups to restore" do
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [])).at_least(:once)

        visit "#{project.path}#{pg.path}/backup-restore"
        expect(page).to have_content "No backups available for this PostgreSQL database."
      end

      it "generates backup download credentials once the minio flag is set" do
        project.set_ff_postgres_backup_download_minio(true)
        create_minio_cluster_for_blob_storage
        allow(Config).to receive(:minio_service_project_id).and_return(Config.postgres_service_project_id)
        expiration = Time.now.utc + 36 * 60 * 60
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [], assume_role: {access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})).at_least(:once)

        visit "#{project.path}#{pg.path}/backup-restore"
        expect(page).to have_content "Backup Download Access"

        click_button "Create download credentials"

        expect(page.status_code).to eq(200)
        expect(page).to have_content "Access Key ID"
        expect(page).to have_content "AKID"
        expect(page).to have_content "https://walg-minio.minio.test:9000"
        expect(page).to have_content "aws s3 sync"
        expect(page).to have_css(".backup-example-box.copyable-content .copy-button")
      end

      it "hides the backup download section for non-aws databases without the minio flag" do
        visit "#{project.path}#{pg.path}/backup-restore"
        expect(page).to have_no_content "Backup Download Access"
        expect(page).to have_no_button "Create download credentials"
      end

      it "shows proper message when a backup exists but the restore window is not open yet" do
        create_minio_cluster_for_blob_storage
        backup = Struct.new(:key, :last_modified)
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", Time.now.utc)])).at_least(:once)

        visit "#{project.path}#{pg.path}/backup-restore"
        expect(page).to have_no_content "Fork PostgreSQL database"
        expect(page).to have_content "Point-in-time restore is not available yet."
        expect(page).to have_content "Backups"
      end

      it "can create a read replica of a PostgreSQL database" do
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc.to_datetime.rfc3339)
        visit "#{project.path}#{pg.path}/read-replica"

        fill_in "#{pg.name}-read-replica", with: "my-read-replica"

        find(".pg-read-replica-create-btn").click

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - my-read-replica")

        visit "#{project.path}#{pg.path}/read-replica"
        expect(page).to have_content("my-read-replica")
      end

      it "cannot create a read replica if project has hit spending cutoff" do
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc.to_datetime.rfc3339)
        visit "#{project.path}#{pg.path}/read-replica"
        cutoff_project(project)

        fill_in "#{pg.name}-read-replica", with: "my-read-replica"
        find(".pg-read-replica-create-btn").click

        expect_cutoff_redirect(project)
        expect(PostgresResource[name: "my-read-replica"]).to be_nil
      end

      it "cannot create a read replica if there is no backup, yet" do
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc.to_datetime.rfc3339)
        visit "#{project.path}#{pg.path}/read-replica"
        pg.timeline.update(cached_earliest_backup_at: nil)

        fill_in "#{pg.name}-read-replica", with: "my-read-replica"

        find(".pg-read-replica-create-btn").click

        expect(page.status_code).to eq(400)
        expect(page).to have_content("Parent server is not ready for read replicas. There are no backups, yet.")
      end

      it "can promote a read replica" do
        create_minio_cluster_for_blob_storage
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc.to_datetime.rfc3339)
        visit "#{project.path}#{pg.path}/read-replica"

        fill_in "#{pg.name}-read-replica", with: "my-read-replica"

        find(".pg-read-replica-create-btn").click

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - my-read-replica")

        visit "#{project.path}#{pg.read_replicas.first.path}/settings"
        find(".promote-btn").click
        expect(page).to have_content "'my-read-replica' will be promoted in a few minutes, please refresh the page"
      end

      it "fails to promote if not a read replica" do
        pg.timeline.update(cached_earliest_backup_at: Time.now.utc.to_datetime.rfc3339)
        visit "#{project.path}#{pg.path}/read-replica"
        expect(page).to have_content "Read Replicas"

        fill_in "#{pg.name}-read-replica", with: "my-read-replica"

        find(".pg-read-replica-create-btn").click

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - my-read-replica")

        pg_read_replica = PostgresResource[name: "my-read-replica"]
        visit "#{project.path}#{pg_read_replica.path}/settings"
        PostgresResource[name: "my-read-replica"].update(parent_id: nil)
        find(".promote-btn").click
        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error("Non read replica servers cannot be promoted.")
      end

      describe "add-aaaa-record" do
        before do
          allow(Config).to receive_messages(postgres_service_hostname: "pg.example.com", postgres_service_hostname_v3: "pg.example.com")
          @dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
          pg.representative_server.vm.update(ephemeral_net6: "::/64")
        end

        it "can add AAAA record if no AAAA exists" do
          visit "#{project.path}#{pg.path}/settings"

          expect(page).to have_content "Add IPv6 (AAAA) DNS record"
          click_button "Add AAAA Record"

          expect(page).to have_flash_notice("The AAAA DNS record will be added in a few seconds")
          expect(pg.reload.semaphores_dataset.where(name: "refresh_dns_record").count).to eq(1)
          vm = pg.representative_server.vm
          expect(pg.dns_zone.records_dataset.where(type: "AAAA").select_map([:name, :data])).to contain_exactly(
            [pg.hostname + ".", vm.ip6_string], [pg.private_hostname + ".", vm.private_ipv6_string],
          )
        end

        it "adds only the public AAAA record for GCP databases" do
          pg.update(location_id: Location[name: "gcp-us-central1"].id)
          visit "#{project.path}#{pg.path}/settings"
          click_button "Add AAAA Record"

          expect(page).to have_flash_notice("The AAAA DNS record will be added in a few seconds")
          expect(pg.dns_zone.records_dataset.where(type: "AAAA").select_map([:name, :data])).to eq [
            [pg.hostname + ".", pg.representative_server.vm.ip6_string],
          ]
        end

        it "does not show button if AAAA record already exists" do
          @dns_zone.insert_record(record_name: pg.hostname, type: "AAAA", ttl: 10, data: "::1")

          visit "#{project.path}#{pg.path}/settings"
          expect(page).to have_no_content "Add IPv6 (AAAA) DNS record"
          expect(page).to have_no_content "Add AAAA Record"
        end

        it "handles race condition when AAAA is added between page load and button click" do
          visit "#{project.path}#{pg.path}/settings"

          @dns_zone.insert_record(record_name: pg.hostname, type: "AAAA", ttl: 10, data: "::1")

          click_button "Add AAAA Record"

          expect(page).to have_flash_error("Cannot add AAAA record for this database")
          expect(page.status_code).to eq(200)

          expect(page).to have_no_content "Add AAAA Record"
        end

        it "does not show button for AWS instances" do
          aws_location = Location.create(
            name: "us-west-2", provider: "aws", display_name: "aws-us-west-2",
            ui_name: "AWS US West 2", visible: true,
          )
          LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
          pg_aws = Prog::Postgres::PostgresResourceNexus.assemble(
            project_id: project.id,
            location_id: aws_location.id,
            name: "pg-aws",
            target_vm_size: "standard-2",
            target_storage_size_gib: 128,
            target_version: "16",
          ).subject

          visit "#{project.path}#{pg_aws.path}/settings"

          expect(page).to have_no_content "Add IPv6 (AAAA) DNS record"
          expect(page).to have_no_content "Add AAAA Record"
        end

        it "does not show button when user does not have edit permissions" do
          AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])

          visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/settings"

          expect(page).to have_no_content "Add IPv6 (AAAA) DNS record"
          expect(page).to have_no_content "Add AAAA Record"
        end
      end

      it "can reset superuser password of PostgreSQL database" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page.title).to eq "Ubicloud - pg-with-permission"
        expect(page).to have_content "Reset superuser password"
        password = pg.superuser_password

        find(".reset-superuser-password-new-password").set("Dummy")
        find(".reset-superuser-password-new-password-repeat").set("DummyPassword123")
        click_button "Reset"
        expect(page).to have_flash_error "Validation failed for following fields: password, repeat_password"
        expect(find_by_id("password-error").text).to eq "Password must have 12 characters minimum. Password must have at least one digit."
        expect(find_by_id("repeat_password-error").text).to eq "Passwords must match."

        expect(pg.reload.superuser_password).to eq password

        find(".reset-superuser-password-new-password").set("DummyPassword123")
        find(".reset-superuser-password-new-password-repeat").set("DummyPassword123")
        click_button "Reset"

        expect(page).to have_flash_notice "The superuser password will be updated in a few seconds"
        expect(pg.reload.superuser_password).to eq("DummyPassword123")
        expect(page.status_code).to eq(200)
      end

      it "can restart PostgreSQL database" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content "Restart"
        click_button "Restart"

        expect(page).to have_flash_notice "'#{pg.name}' will be restarted in a few seconds"
        expect(page.status_code).to eq(200)
        expect(pg.servers.map { it.restart_set? }).to all(be true)
      end

      it "can cancel storage auto-scale" do
        pg.incr_storage_auto_scale_action_performed_90
        Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: pg.strand.id)
        allow(Util).to receive(:send_email)

        visit "#{project.path}#{pg.path}/settings"
        click_button "Cancel Scale-Up"

        expect(page).to have_flash_notice "Storage auto-scale has been canceled. The operation will be rolled back."
      end

      it "shows error when cancel storage auto-scale fails" do
        pg.incr_storage_auto_scale_action_performed_90
        st = Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: pg.strand.id)
        allow(Util).to receive(:send_email)

        visit "#{project.path}#{pg.path}/settings"
        st.update(label: "recycle_representative_server")
        click_button "Cancel Scale-Up"

        expect(page).to have_flash_error "Unable to cancel storage auto-scale. The operation may have already progressed too far."
      end

      it "does not show cancel button when auto-scale is not in progress" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_no_content "Cancel automatic storage scale-up"
      end

      it "can failover PostgreSQL database" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content "Recycle"
        click_button "Recycle"

        expect(page).to have_flash_notice "'#{pg.name}' will be recycled soon"
        expect(page.status_code).to eq(200)
        expect(pg.representative_server.recycle_by_user_request_set?).to be true
      end

      it "doesn't show reset button when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:delete"])

        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/settings"
        expect(page.title).to eq "Ubicloud - pg-without-permission"

        expect { find ".restart-btn" }.to raise_error Capybara::ElementNotFound
      end

      it "shows metrics if the resource is not creating" do
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/charts"
        expect(page).to have_content "CPU Usage"
      end

      it "does not show metrics the resource is creating" do
        pg.strand.update(label: "wait_servers")
        visit "#{project.path}#{pg.path}/charts"
        expect(page).to have_no_content "CPU Usage"
      end
    end

    describe "firewall" do
      it "shows link to firewall networking page if customer firewall exists" do
        visit "#{project.path}#{pg.path}/networking"

        expect(page).to have_content "Firewall Rules"
        expect(page).to have_no_content "0.0.0.0/0"
        expect(page).to have_content "You can manage firewall rules using the firewall for this PostgreSQL database"
        click_link "manage firewall rules using the firewall for this PostgreSQL database"
        expect(page.title).to eq "Ubicloud - #{pg.ubid}-firewall"
      end

      it "shows link to private subnet networking page if customer firewall was destroyed" do
        fw = pg.customer_firewall
        fw.remove_all_private_subnets
        fw.destroy
        visit "#{project.path}#{pg.path}/networking"

        expect(page).to have_content "Firewall Rules"
        expect(page).to have_no_content "0.0.0.0/0"
        expect(page).to have_content "The firewall related to this PostgreSQL database was deleted or detached from the related private subnet"
        click_link "private subnet"
        expect(page.title).to eq "Ubicloud - #{pg.ubid}-subnet"
      end
    end

    describe "vpc peering" do
      let(:aws_location) {
        Location.create(name: "us-west-2", provider: "aws", display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true).tap {
          LocationAz.create(location_id: it.id, az: "a", zone_id: "usw2-az1")
        }
      }

      let(:aws_pg) {
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: aws_location.id,
          name: "pg-aws",
          target_vm_size: "standard-2",
          target_storage_size_gib: 128,
          target_version: "16",
        ).subject
      }

      let(:intro) { "Reach this database from your own AWS VPC over private addresses. Your connection string does not change." }
      let(:replica_note) { "This read replica has its own private subnet and needs its own peering." }
      let(:primary_note) { "Each read replica has its own private subnet. Open a replica's Networking tab to peer it." }
      let(:delete_note) { "The database will no longer be reachable over the VPC peerings of its private subnet." }

      before do
        allow(Config).to receive(:vpc_peering_enabled).and_return(true)
      end

      it "links the networking tab to the VPC peering tab of the database's private subnet only while VPC peering is enabled" do
        allow(Config).to receive(:vpc_peering_enabled).and_return(false)
        visit "#{project.path}#{aws_pg.path}/networking"
        expect(page).to have_content "Firewall Rules"
        expect(page).to have_no_content intro

        allow(Config).to receive(:vpc_peering_enabled).and_return(true)
        page.refresh
        expect(page).to have_content "VPC Peering"
        expect(page).to have_content intro
        expect(page).to have_no_content replica_note
        expect(page).to have_no_content primary_note

        click_link "Manage VPC peering"
        expect(page.title).to eq "Ubicloud - #{aws_pg.ubid}-subnet"
        expect(page).to have_current_path "#{project.path}#{aws_pg.private_subnet.path}/vpc-peering"
        expect(page).to have_content "No VPC peerings yet."
      end

      it "hides the link to the VPC peering tab from a user who cannot view the private subnet" do
        aws_pg
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        visit "#{project.path}#{aws_pg.path}/networking"

        expect(page).to have_content intro
        expect(page).to have_no_link "Manage VPC peering"
      end

      it "tells a read replica and its primary that each one needs its own peering" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: aws_location.id,
          name: "pg-aws-replica",
          target_vm_size: "standard-2",
          target_storage_size_gib: 128,
          parent_id: aws_pg.id,
        ).subject

        visit "#{project.path}#{replica.path}/networking"
        expect(page).to have_content replica_note
        expect(page).to have_no_content primary_note
        click_link "Manage VPC peering"
        expect(page.title).to eq "Ubicloud - #{replica.ubid}-subnet"

        visit "#{project.path}#{aws_pg.path}/networking"
        expect(page).to have_content primary_note
        expect(page).to have_no_content replica_note
      end

      it "warns in the delete card only when the database's private subnet has VPC peerings and VPC peering is enabled" do
        visit "#{project.path}#{aws_pg.path}/settings"
        expect(page).to have_content "This action will permanently delete this PostgreSQL database."
        expect(page).to have_no_content delete_note

        other_ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "other-ps", location_id: aws_location.id).subject
        Prog::Vnet::VpcPeeringNexus.assemble(other_ps, peer_account_id: "111122223333", peer_vpc_id: "vpc-0cccccccccccccccc", aws: {peer_region: "us-west-2"})
        page.refresh
        expect(page).to have_no_content delete_note

        Prog::Vnet::VpcPeeringNexus.assemble(aws_pg.private_subnet, peer_account_id: "111122223333", peer_vpc_id: "vpc-0bbbbbbbbbbbbbbbb", aws: {peer_region: "us-west-2"})
        page.refresh
        expect(page).to have_content delete_note

        allow(Config).to receive(:vpc_peering_enabled).and_return(false)
        page.refresh
        expect(page).to have_no_content delete_note
      end

      it "does not offer the private connection string for an active VPC peering" do
        Prog::Vnet::VpcPeeringNexus.assemble(aws_pg.private_subnet, peer_account_id: "111122223333", peer_vpc_id: "vpc-0bbbbbbbbbbbbbbbb", aws: {peer_region: "us-west-2"}).subject.update(state: "active")
        aws_pg.strand.update(label: "wait")
        visit "#{project.path}#{aws_pg.path}/connection"

        expect(page).to have_no_content "No connection information available"
        expect(page).to have_no_content "Use Private DNS?"
      end
    end

    describe "vpc peering in GCP" do
      let(:gcp_location) { Location[name: "gcp-us-central1"] }

      let(:gcp_pg) {
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: gcp_location.id,
          name: "pg-gcp",
          target_vm_size: "c4a-standard-lssd-4",
          target_storage_size_gib: 375,
          target_version: "16",
        ).subject.tap {
          Prog::Vnet::Gcp::VpcNexus.assemble(project.id, gcp_location.id, dedicated_for_subnet_id: it.private_subnet_id).subject.add_private_subnet(it.private_subnet)
        }
      }

      let(:intro) { "Reach this database from your own GCP VPC network over private addresses. Once a peering is active, use the private connection string on the Connection tab." }

      before do
        LocationCredentialGcp.create_with_id(gcp_location, project_id: "ubicloud-test", service_account_email: "test@ubicloud-test.iam.gserviceaccount.com", credentials_json: "{}")
        allow(Config).to receive(:vpc_peering_enabled).and_return(true)
        project.set_ff_vpc_peering_gcp(true)
      end

      def assemble_peering
        Prog::Vnet::VpcPeeringNexus.assemble(gcp_pg.private_subnet, peer_account_id: "customer-project", peer_vpc_id: "projects/customer-project/global/networks/customer-vpc").subject
      end

      it "links the networking tab to the VPC peering tab of the database's private subnet for users who can view it" do
        visit "#{project.path}#{gcp_pg.path}/networking"
        expect(page).to have_content intro
        expect(page).to have_no_content "Your connection string does not change."

        click_link "Manage VPC peering"
        expect(page.title).to eq "Ubicloud - #{gcp_pg.ubid}-subnet"
        expect(page).to have_current_path "#{project.path}#{gcp_pg.private_subnet.path}/vpc-peering"
        expect(page).to have_content "Ubicloud VPC network #{gcp_pg.private_subnet.gcp_vpc.name}", normalize_ws: true

        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        visit "#{project.path}#{gcp_pg.path}/networking"
        expect(page).to have_content intro
        expect(page).to have_no_link "Manage VPC peering"
      end

      it "offers the private connection string only while a VPC peering of the database's private subnet is active" do
        DnsZone.create(project_id: postgres_project.id, name: gcp_pg.hostname_suffix)
        gcp_pg.strand.update(label: "wait")
        visit "#{project.path}#{gcp_pg.path}/connection"
        expect(page).to have_no_content "No connection information available"
        expect(page).to have_no_content "Use Private DNS?"

        vp = assemble_peering
        page.refresh
        expect(page).to have_no_content "Use Private DNS?"

        vp.update(state: "active")
        page.refresh
        expect(page).to have_content "Use Private DNS?"
        expect(page.find(".connection-info-box-url-5432-private .copyable-content")["data-content"]).to start_with "postgresql://postgres:#{gcp_pg.superuser_password}@#{gcp_pg.private_hostname}:5432/postgres?"

        vp.incr_destroy
        page.refresh
        expect(page).to have_no_content "Use Private DNS?"
      end

      it "warns in the delete card when the database's private subnet has VPC peerings" do
        visit "#{project.path}#{gcp_pg.path}/settings"
        expect(page).to have_content "This action will permanently delete this PostgreSQL database."
        expect(page).to have_no_content "The database will no longer be reachable over the VPC peerings of its private subnet."

        assemble_peering
        page.refresh
        expect(page).to have_content "The database will no longer be reachable over the VPC peerings of its private subnet."
      end
    end

    describe "metric-destination" do
      it "can create metric destination" do
        visit "#{project.path}#{pg.path}/charts"
        find(".metric-destination-create-button").click
        fill_in "username", with: "username"
        expect(page).to have_flash_error "empty string provided for parameter url"

        fill_in "url", with: "https://example.com"
        find(".metric-destination-password").set("password")
        find(".metric-destination-create-button").click
        expect(page.title).to eq "Ubicloud - pg-with-permission"
        expect(page).to have_flash_notice "Metric destination is created"
        expect(page).to have_content "https://example.com"
        expect(pg.reload.metric_destinations.count).to eq(1)
      end

      it "can delete metric destinations" do
        md = PostgresMetricDestination.create(
          postgres_resource_id: pg.id,
          url: "https://example.com",
          username: "username",
          password: "password",
        )
        visit "#{project.path}#{pg.path}/charts"

        find("#md-delete-#{md.ubid} .delete-btn").click
        expect(page).to have_flash_notice("PostgreSQL metric destination deleted.")
        expect(pg.reload.metric_destinations.count).to eq(0)
      end

      it "cannot delete metric destination if it is not exist" do
        md = PostgresMetricDestination.create(
          postgres_resource_id: pg.id,
          url: "https://example.com",
          username: "username",
          password: "password",
        )

        visit "#{project.path}#{pg.path}/charts"
        md.this.update(id: PostgresMetricDestination.generate_uuid)

        find("#md-delete-#{md.ubid} .delete-btn").click
        expect(page).to have_flash_notice("PostgreSQL metric destination deleted.")
        expect(pg.reload.metric_destinations.count).to eq(1)
      end
    end

    describe "logs" do
      let(:parseable_client) { instance_double(Parseable::Client) }

      before do
        pg.strand.update(label: "wait")
      end

      it "does not show logs if the resource is creating" do
        pg.strand.update(label: "wait_servers")
        visit "#{project.path}#{pg.path}/logs"
        expect(page).to have_content "Logs are not available"
      end

      it "shows database logs with filters and context" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        rows = [{
          "log_id" => "0196a9f7-0000-7000-8000-000000000001",
          "time_unix_nano" => "2026-05-08T10:00:00.123",
          "stream" => "postgres",
          "severity_text" => "ERROR",
          "body" => "foo failed",
          "instance" => "ps123456",
          "server_role" => "primary",
          "remote_host_port" => "10.0.0.1:5432",
          "dbname" => "app",
          "pid" => "1234",
          "user" => "alice",
        }]
        start_str = (Time.now.utc - 30 * 60).iso8601
        end_str = Time.now.utc.iso8601
        expect(parseable_client).to receive(:query).with(
          a_string_including("\"stream\" = 'postgres'", "\"server_role\" = 'primary'", "\"severity_text\" = 'ERROR'", "\"message\" LIKE '%foo|bar%'"),
          start_time: anything, end_time: anything,
        ).and_return(rows)

        visit "#{project.path}#{pg.path}/logs?start=#{CGI.escape(start_str)}&end=#{CGI.escape(end_str)}&stream_name=postgres&server_role=primary&severity_level=ERROR&query_pattern=foo%7Cbar&max_log_lines=100"

        expect(page).to have_select("stream_name", selected: "postgres")
        expect(page).to have_select("server_role", selected: "primary")
        expect(page).to have_select("severity_level", selected: "ERROR")
        expect(page).to have_content("2026-05-08 10:00:00.123")
        expect(page).to have_content("foo failed")
        expect(page).to have_content("1234")
        expect(page).to have_content("app")
        expect(page).to have_content("alice")
        expect(page).to have_content("10.0.0.1:5432")
      end

      it "shows pagination link preserving current filters" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        rows = Array.new(51) { |i|
          {
            "log_id" => "0196a9f7-0000-7000-8000-#{i.to_s.rjust(12, "0")}",
            "time_unix_nano" => "2026-05-08T10:00:00",
            "stream" => "postgres",
            "severity_text" => "INFO",
            "body" => "msg",
            "instance" => "ps123456",
            "server_role" => "primary",
          }
        }
        expect(parseable_client).to receive(:query).and_return(rows)

        start_str = (Time.now.utc - 30 * 60).iso8601
        end_str = Time.now.utc.iso8601
        visit "#{project.path}#{pg.path}/logs?start=#{CGI.escape(start_str)}&end=#{CGI.escape(end_str)}&stream_name=postgres&severity_level=INFO&query_pattern=foo&max_log_lines=50"

        expect(page).to have_content("Showing 50 most recent log lines. More logs are available")
        expect(page).to have_content("increase the limit above.")
        href = find("a", text: /load the next page/)[:href]
        expect(href).to include("start=#{CGI.escape(start_str)}")
        expect(href).to include("stream_name=postgres")
        expect(href).to include("severity_level=INFO")
        expect(href).to include("query_pattern=foo")
        expect(href).to include("pagination_key=0196a9f7-0000-7000-8000-000000000049")
      end

      it "does not ask to increase limit if already at max" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        rows = Array.new(501) { |i|
          {
            "log_id" => "0196a9f7-0000-7000-8000-#{i.to_s.rjust(12, "0")}",
            "time_unix_nano" => "2026-05-08T10:00:00",
            "stream" => "postgres",
            "severity_text" => "INFO",
            "body" => "msg",
            "instance" => "ps123456",
            "server_role" => "primary",
          }
        }
        expect(parseable_client).to receive(:query).and_return(rows)

        start_str = (Time.now.utc - 30 * 60).iso8601
        end_str = Time.now.utc.iso8601
        visit "#{project.path}#{pg.path}/logs?start=#{CGI.escape(start_str)}&end=#{CGI.escape(end_str)}&stream_name=postgres&severity_level=INFO&query_pattern=foo&max_log_lines=500"

        expect(page).to have_content("Showing 500 most recent log lines. More logs are available")
        expect(page).to have_no_content("increase the limit above.")
        href = find("a", text: /load the next page/)[:href]
        expect(href).to include("start=#{CGI.escape(start_str)}")
        expect(href).to include("stream_name=postgres")
        expect(href).to include("severity_level=INFO")
        expect(href).to include("query_pattern=foo")
        expect(href).to include("pagination_key=0196a9f7-0000-7000-8000-000000000499")
      end

      it "shows inline error for invalid log query" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        expect(parseable_client).not_to receive(:query)

        start_str = Time.now.utc.iso8601
        end_str = (Time.now.utc - 30 * 60).iso8601
        visit "#{project.path}#{pg.path}/logs?start=#{CGI.escape(start_str)}&end=#{CGI.escape(end_str)}"

        expect(page).to have_content("End time must be after start time")
        expect(page).to have_content("Log Destinations")
      end

      it "shows a message when no logs are found" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        expect(parseable_client).to receive(:query).and_return([])

        visit "#{project.path}#{pg.path}/logs"

        expect(page).to have_content("No logs found in the selected time range.")
      end

      it "shows logs with unparseable timestamps, various severity levels, and no context" do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
        rows = [
          ["invalid", "WARN"],
          ["2026-05-08T10:00:01", "DEBUG"],
          ["2026-05-08T10:00:02", "UNSPECIFIED"],
          ["2026-05-08T10:00:03", nil],
          ["2026-05-08T10:00:04", "INFO"],
        ].map.with_index { |(time, severity), i|
          {
            "log_id" => "0196a9f7-0000-7000-8000-#{i.to_s.rjust(12, "0")}",
            "time_unix_nano" => time,
            "stream" => "postgres",
            "severity_text" => severity,
            "body" => "msg-#{i}",
            "server_role" => "primary",
          }
        }
        expect(parseable_client).to receive(:query).and_return(rows)

        visit "#{project.path}#{pg.path}/logs"

        expect(page).to have_content("invalidZ")
        expect(page).to have_css("span.text-yellow-600", text: "WARN")
        expect(page).to have_css("span.text-gray-400", text: "DEBUG")
        expect(page).to have_css("span.text-gray-400", text: "NONE", count: 2)
        expect(page).to have_css("span.text-sky-600", text: "INFO")
        expect(page).to have_no_css("details")
      end

      it "does not show log destination edit options without edit permission" do
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])

        visit "#{project.path}#{pg.path}/logs"
        expect(page).to have_content("No log destinations configured.")
        expect(page).to have_css("td[colspan='3']")
        expect(page).to have_no_content("Add Log Destination")

        ld = PostgresLogDestination.create(postgres_resource_id: pg.id, name: "graylog", type: "syslog", url: "tcp://logs.example.com:6514")
        visit "#{project.path}#{pg.path}/logs"
        expect(page).to have_content("graylog")
        expect(page).to have_no_css("#ld-delete-#{ld.ubid}")
      end

      it "redisplays otlp log destination form on validation failure" do
        visit "#{project.path}#{pg.path}/logs"
        _csrf = all("input[name='_csrf']", visible: :all).last.value
        page.driver.post "#{project.path}#{pg.path}/log-destination", {
          name: "nr", type: "otlp", url_suffix: "bad host",
          header_keys: ["api-key", ""],
          header_values: ["secret", "ignored"],
          _csrf:,
        }
        expect(page.status_code).to eq(400)
        expect(page.body).to include("OTLP Endpoint URL")
        expect(Capybara.string(page.body)).to have_field("url-display", with: "bad host")
        expect(page.body).to include('value="api-key"')
        expect(page.body).not_to include('value="ignored"')
        expect(page.body).not_to include("No logs found")
        expect(pg.reload.log_destinations).to be_empty
      end

      it "redisplays syslog log destination form on validation failure" do
        visit "#{project.path}#{pg.path}/logs"
        _csrf = all("input[name='_csrf']", visible: :all).last.value
        page.driver.post "#{project.path}#{pg.path}/log-destination", {
          name: "mezmo", type: "syslog", url_suffix: "logs.example.com",
          structured_data_ids: ["honeybadger@61642", "", "honeybadger@61642"],
          structured_data_keys: ["api_key", "ignored", ""],
          structured_data_values: ["secret", "ignored", "ignored"],
          _csrf:,
        }
        expect(page.status_code).to eq(400)
        expect(page.body).to include("Syslog TCP Endpoint")
        expect(Capybara.string(page.body)).to have_field("url-display", with: "logs.example.com")
        expect(page.body).to include('data-sd-id="honeybadger@61642"')
        expect(page.body).to include('value="secret"')
        expect(page.body).not_to include('value="ignored"')

        page.driver.post "#{project.path}#{pg.path}/log-destination", {
          name: "mezmo", type: "syslog", url_suffix: "logs.example.com",
          structured_data_ids: [""],
          structured_data_keys: [""],
          structured_data_values: [""],
          _csrf:,
        }
        expect(page.status_code).to eq(400)
        expect(page.body).to include("Syslog TCP Endpoint")
        expect(page.body).not_to include('data-sd-id="honeybadger@61642"')
        expect(pg.reload.log_destinations).to be_empty
      end

      it "can create an otlp log destination" do
        visit "#{project.path}#{pg.path}/logs"
        fill_in "Name", with: "nr"
        fill_in "url-display", with: "otlp.nr-data.net"
        click_button "Add"
        expect(page).to have_flash_notice("Log destination is created")
        ld = pg.reload.log_destinations.first
        expect(ld.name).to eq "nr"
        expect(ld.type).to eq "otlp"
        expect(ld.url).to eq "https://otlp.nr-data.net"
        expect(ld.options).to be_nil
      end

      it "can create an otlp log destination with headers, ignoring rows with empty keys" do
        visit "#{project.path}#{pg.path}/logs"
        _csrf = all("input[name='_csrf']", visible: :all).last.value
        page.driver.post "#{project.path}#{pg.path}/log-destination", {
          name: "nr", type: "otlp", url_suffix: "otlp.nr-data.net",
          header_keys: ["api-key", ""],
          header_values: ["secret", "ignored"],
          _csrf:,
        }
        expect(page.status_code).to eq(302)
        expect(pg.reload.log_destinations.first.options).to eq({"headers" => {"api-key" => "secret"}})
      end

      it "can create a syslog log destination without structured_data" do
        visit "#{project.path}#{pg.path}/logs"
        fill_in "Name", with: "mezmo"
        find_by_id("log-destination-type", visible: :all).set("syslog")
        fill_in "url-display", with: "syslog-a.logdna.com:6514"
        click_button "Add"
        expect(page).to have_flash_notice("Log destination is created")
        ld = pg.reload.log_destinations.first
        expect(ld.name).to eq "mezmo"
        expect(ld.type).to eq "syslog"
        expect(ld.url).to eq "tcp://syslog-a.logdna.com:6514"
        expect(ld.options).to be_nil
      end

      it "can create a syslog log destination with structured_data, ignoring rows with empty sd_id or key" do
        visit "#{project.path}#{pg.path}/logs"
        _csrf = all("input[name='_csrf']", visible: :all).last.value
        page.driver.post "#{project.path}#{pg.path}/log-destination", {
          name: "mezmo", type: "syslog", url_suffix: "logs.example.com:6514",
          structured_data_ids: ["honeybadger@61642", "honeybadger@61642", "", "honeybadger@61642"],
          structured_data_keys: ["api_key", "env", "ignored", ""],
          structured_data_values: ["secret", "prod", "ignored", "ignored"],
          _csrf:,
        }
        expect(page.status_code).to eq(302)
        expect(pg.reload.log_destinations.first.options).to eq({"structured_data" => {"honeybadger@61642" => {"api_key" => "secret", "env" => "prod"}}})
      end

      it "can delete log destination" do
        ld = PostgresLogDestination.create(
          postgres_resource_id: pg.id,
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        )
        visit "#{project.path}#{pg.path}/logs"

        find("#ld-delete-#{ld.ubid} .delete-btn").click
        expect(page).to have_flash_notice("PostgreSQL log destination deleted.")
        expect(pg.reload.log_destinations.count).to eq(0)
      end

      it "shows success notice when log destination was already deleted" do
        ld = PostgresLogDestination.create(
          postgres_resource_id: pg.id,
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        )
        visit "#{project.path}#{pg.path}/logs"
        ld.this.update(id: PostgresLogDestination.generate_uuid)

        find("#ld-delete-#{ld.ubid} .delete-btn").click
        expect(page).to have_flash_notice("PostgreSQL log destination deleted.")
        expect(pg.reload.log_destinations.count).to eq(1)
      end
    end

    describe "ca-certificates" do
      it "does not show link if certificates are not available, and shows error if they are requested" do
        visit "#{project.path}#{pg.path}/connection"
        expect(page).to have_no_content "CA Certificates"

        visit "#{project.path}#{pg.path}/ca-certificates"
        expect(page).to have_flash_error "Certificate authority certificates for this database have not yet been generated"

        pg.update(hostname_version: "v3")
        expect(Config).to receive(:acme_email).and_return("acme@example.com").at_least(:once)
        DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
        visit "#{project.path}#{pg.path}/ca-certificates"
        expect(page).to have_flash_error "This database uses certificates from a public signed certificate authority"
      end

      it "downloads certificates if available" do
        pg.update(root_cert_1: "a", root_cert_2: "b")
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/connection"

        page.find(".download-btn").click
        expect(page.response_headers["content-type"]).to eq("application/x-pem-file")
        expect(page.response_headers["content-disposition"]).to include("attachment; filename=\"#{pg.name}.pem\"")
        expect(page.body).to eq("a\nb")
      end
    end

    describe "set-maintenance-window" do
      it "sets maintenance window to nil when empty string is passed" do
        pg.update(maintenance_window_start_at: 9)
        visit "#{project.path}#{pg.path}/settings"

        select "No Maintenance Window", from: "maintenance_window_start_at"
        click_button "Set"
        expect(pg.reload.maintenance_window_start_at).to be_nil
        expect(page).to have_flash_notice "Maintenance window is unset"
      end

      it "warns when the maintenance window overlaps the backup window" do
        pg.timeline.update(backup_window_start_at: 4)
        visit "#{project.path}#{pg.path}/settings"

        select "03:00 - 05:00 (UTC)", from: "maintenance_window_start_at"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is set. Backups may run during the maintenance window. If maintenance occurs during this period, backup schedules may be delayed."
      end

      it "sets maintenance window to 0 when 0 is passed" do
        pg.update(maintenance_window_start_at: 9)
        visit "#{project.path}#{pg.path}/settings"

        select "00:00 - 02:00 (UTC)", from: "maintenance_window_start_at"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is set"
        expect(pg.reload.maintenance_window_start_at).to eq(0)
      end

      it "sets maintenance window days" do
        project.set_ff_postgres_enable_maintenance_window_days(true)
        visit "#{project.path}#{pg.path}/settings"

        select "09:00 - 11:00 (UTC)", from: "maintenance_window_start_at"
        check "Monday"
        check "Wednesday"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is set"

        pg.reload
        expect(pg.maintenance_window_start_at).to eq(9)
        expect(pg.maintenance_window_day_names).to eq(["mon", "wed"])
      end

      it "clears maintenance window days when unchecked" do
        project.set_ff_postgres_enable_maintenance_window_days(true)
        pg.update(maintenance_window_start_at: 9, maintenance_window_days_bitmask: (1 << 0))
        visit "#{project.path}#{pg.path}/settings"

        expect(page).to have_checked_field("Monday")
        uncheck "Monday"
        click_button "Set"
        expect(page).to have_flash_notice "Maintenance window is set"

        pg.reload
        expect(pg.maintenance_window_days_bitmask).to eq(0)
      end
    end

    describe "set-backup-schedule" do
      before { project.set_ff_postgres_backup_schedule(true) }

      it "does not show the card without the feature flag" do
        project.set_ff_postgres_backup_schedule(false)
        visit "#{project.path}#{pg.path}/settings"

        expect(page).to have_no_content "Backup Schedule"
      end

      it "sets the backup schedule" do
        visit "#{project.path}#{pg.path}/settings"

        select "03:00 (UTC)", from: "backup_window_start_at"
        select "12 hours", from: "backup_period_hours"
        fill_in "backup_retention_days", with: "14"
        click_button "Save"
        expect(page).to have_flash_notice "Backup schedule is updated"

        timeline = pg.timeline.reload
        expect([timeline.backup_window_start_at, timeline.backup_period_hours, timeline.backup_retention_days]).to eq([3, 12, 14])
      end

      it "resets a blank retention to the default" do
        pg.timeline.update(backup_retention_days: 20)
        visit "#{project.path}#{pg.path}/settings"

        fill_in "backup_retention_days", with: ""
        click_button "Save"
        expect(page).to have_flash_notice "Backup schedule is updated"
        expect(pg.timeline.reload.backup_retention_days).to eq(7)
      end

      it "unsets the start hour" do
        pg.timeline.update(backup_window_start_at: 3)
        visit "#{project.path}#{pg.path}/settings"

        select "Any time", from: "backup_window_start_at"
        click_button "Save"
        expect(page).to have_flash_notice "Backup schedule is updated"
        expect(pg.timeline.reload.backup_window_start_at).to be_nil
      end

      it "lists the overlapping start hours for the live maintenance warning" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_no_css("#backup-maintenance-warning", visible: :all)

        pg.update(maintenance_window_start_at: 3)
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_css("#backup-maintenance-warning", text: "Backups may run during the maintenance window", visible: :all)
        overlaps = JSON.parse(page.find_by_id("backup-schedule-form")["data-backup-overlaps"])
        expect(overlaps["24"]).to eq([3, 4])
        expect(overlaps["12"]).to eq([3, 4, 15, 16])
      end

      it "shows the current long period without the flag and warns when backups overlap the maintenance window" do
        pg.update(maintenance_window_start_at: 3)
        pg.timeline.this.update(backup_period_hours: 72, backup_retention_days: 10)
        visit "#{project.path}#{pg.path}/settings"

        select "03:00 (UTC)", from: "backup_window_start_at"
        expect(page).to have_select("backup_period_hours", selected: "72 hours")
        click_button "Save"
        expect(page).to have_flash_notice "Backup schedule is updated. Backups may run during the maintenance window. If maintenance occurs during this period, backup schedules may be delayed."
      end

      it "offers periods longer than 24 hours only with the long period flag" do
        visit "#{project.path}#{pg.path}/settings"
        expect(page.find_by_id("backup_period_hours").all("option").map(&:value)).to eq(%w[6 8 12 24])

        project.set_ff_postgres_backup_long_period(true)
        visit "#{project.path}#{pg.path}/settings"
        expect(page.find_by_id("backup_period_hours").all("option").map(&:value)).to eq(%w[6 8 12 24 48 72 168])
      end

      it "keeps showing a long period the project already uses without the flag" do
        pg.timeline.update(backup_period_hours: 72)
        visit "#{project.path}#{pg.path}/settings"
        expect(page.find_by_id("backup_period_hours").all("option").map(&:value)).to eq(%w[6 8 12 24 72])
      end

      it "keeps the submitted values when the form has errors" do
        visit "#{project.path}#{pg.path}/settings"

        select "03:00 (UTC)", from: "backup_window_start_at"
        select "12 hours", from: "backup_period_hours"
        fill_in "backup_retention_days", with: "40"
        click_button "Save"

        expect(page).to have_flash_error(/backup_retention_days/)
        expect(page).to have_select("backup_window_start_at", selected: "03:00 (UTC)")
        expect(page).to have_select("backup_period_hours", selected: "12 hours")
      end

      it "reports validation errors" do
        visit "#{project.path}#{pg.path}/settings"

        fill_in "backup_retention_days", with: "40"
        click_button "Save"
        expect(page).to have_flash_error(/backup_retention_days/)
      end

      it "does not show the card for databases that are not primary" do
        pg.representative_server.update(timeline_access: "fetch")
        visit "#{project.path}#{pg.path}/settings"

        expect(page).to have_no_content "Backup Schedule"
      end
    end

    describe "rename" do
      it "can rename PostgreSQL database" do
        pg.update(hostname_version: "v2")
        old_name = pg.name
        visit "#{project.path}#{pg.path}/settings"
        expect(page).to have_content("Renaming a PostgreSQL database changes the connection info")

        fill_in "name", with: "new-name%"
        click_button "Rename"
        expect(page).to have_flash_error("Validation failed for following fields: name")
        expect(page).to have_content("Name must only contain lowercase letters, numbers, and hyphens and have max length 63.")
        expect(pg.reload.name).to eq old_name

        expect(pg.semaphores_dataset.all).to eq []
        fill_in "name", with: "new-name"
        click_button "Rename"
        expect(page).to have_flash_notice("Name updated")
        expect(pg.reload.name).to eq "new-name"
        expect(page).to have_content("new-name")
        expect(pg.semaphores_dataset.select_order_map(:name)).to eq %w[refresh_certificates refresh_dns_record].freeze
        expect(pg.representative_server.semaphores_dataset.select_order_map(:name)).to eq %w[configure_logs configure_metrics initial_provisioning].freeze
      end

      it "does not refresh certificates when renaming PostgreSQL database with hostname version v3" do
        pg.update(hostname_version: "v3")
        visit "#{project.path}#{pg.path}/settings"
        expect(pg.semaphores_dataset.all).to eq []
        fill_in "name", with: "new-name"
        click_button "Rename"
        expect(page).to have_flash_notice("Name updated")
        expect(pg.reload.name).to eq "new-name"
        expect(pg.semaphores_dataset.select_map(:name)).to eq %w[refresh_dns_record].freeze
      end

      it "does not show rename option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])
        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/settings"
        expect(page).to have_no_content("Rename")
      end
    end

    describe "delete" do
      it "can delete PostgreSQL database" do
        visit "#{project.path}#{pg.path}/settings"

        within("#postgres-delete-#{pg.ubid}") do
          click_button "Delete"
        end
        expect(page).to have_flash_notice("PostgreSQL database scheduled for deletion.")

        expect(pg.destroy_set?(cached: false)).to be true
      end

      it "can not delete PostgreSQL database when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:edit"])

        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/settings"
        expect(page.title).to eq "Ubicloud - pg-without-permission"

        expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
      end
    end

    describe "config" do
      it "can view configuration" do
        pg.update(user_config: {"max_connections" => "120"})
        visit "#{project.path}#{pg.path}/config"

        expect(page).to have_content "PostgreSQL Configuration"
        expect(page).to have_field "pg_config_keys[]", with: "max_connections"
        expect(page).to have_field "pg_config_values[]", with: "120"
      end

      it "shows restart required warning for restart-required configs" do
        pg.update(user_config: {"max_connections" => "120"})
        visit "#{project.path}#{pg.path}/config"

        expect(page).to have_css ".restart-warning"
      end

      it "does not show restart required warning for non-restart configs" do
        pg.update(user_config: {"work_mem" => "16MB"})
        visit "#{project.path}#{pg.path}/config"

        expect(page).to have_no_css ".restart-warning"
      end

      it "does not show restart required warning for pgbouncer configs" do
        pg.update(pgbouncer_user_config: {"max_client_conn" => "200"})
        visit "#{project.path}#{pg.path}/config"

        within ".pgbouncer-config-card" do
          expect(page).to have_no_css ".restart-warning"
        end
      end

      it "does not show update button when user does not have permissions" do
        pg_wo_permission.update(user_config: {"max_connections" => "120"})
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])

        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/config"
        expect(page.title).to eq "Ubicloud - pg-without-permission"

        expect { find ".delete-config-btn" }.to raise_error Capybara::ElementNotFound
        expect { find ".save-config-btn" }.to raise_error Capybara::ElementNotFound
      end

      it "shows update button when user has permissions" do
        visit "#{project.path}#{pg.path}/config"
        expect(page).to have_button "Save"

        expect { find ".pg-config-card .delete-config-btn" }.not_to raise_error
        expect { find ".save-config-btn" }.not_to raise_error
      end

      it "can update configuration" do
        pg
        pg.update(user_config: {"max_connections" => "120"})
        visit "#{project.path}#{pg.path}/config"

        within ".pg-config-card .new-config" do
          fill_in "pg_config_keys[]", with: "max_connections"
          fill_in "pg_config_values[]", with: "240"
        end
        click_button "Save"

        expect(page).to have_field "pg_config_keys[]", with: "max_connections"
        expect(page).to have_field "pg_config_values[]", with: "240"
        expect(page).to have_flash_notice "Configuration updated successfully. The changes in the following parameters require a database restart to take effect: max_connections. You can restart the database by clicking the 'Restart' button in the 'Settings' page."
      end

      it "does not show restart message for non-restart configs" do
        pg
        visit "#{project.path}#{pg.path}/config"

        within ".pg-config-card .new-config" do
          fill_in "pg_config_keys[]", with: "work_mem"
          fill_in "pg_config_values[]", with: "16MB"
        end
        click_button "Save"

        expect(page).to have_flash_notice "Configuration updated successfully."
        expect(page).to have_no_content "restart to take effect"
        expect(pg.reload.user_config).to eq({"work_mem" => "16MB"})
      end

      it "shows errors when an unknown configuration is provided" do
        pg.update(user_config: {"max_connections" => "120"})
        visit "#{project.path}#{pg.path}/config"

        within ".pg-config-card .new-config" do
          fill_in "pg_config_keys[]", with: "invalid"
          fill_in "pg_config_values[]", with: "invalid"
        end
        click_button "Save"

        expect(page).to have_content "Unknown configuration parameter"
        expect(page).to have_flash_error "Validation failed for following fields: pg_config.invalid"
        expect(pg.reload.user_config).to eq({"max_connections" => "120"})
      end

      it "shows errors when an invalid configuration is provided" do
        pg.update(user_config: {"max_connections" => "120"})
        visit "#{project.path}#{pg.path}/config"

        within ".pg-config-card .new-config" do
          fill_in "pg_config_keys[]", with: "work_mem"
          fill_in "pg_config_values[]", with: "16iB"
        end
        click_button "Save"

        expect(page).to have_flash_error "Validation failed for following fields: pg_config.work_mem"
        expect(page).to have_content "must match pattern: [0-9]+(kB|MB|GB|TB)?"
        expect(pg.reload.user_config).to eq({"max_connections" => "120"})
      end
    end

    describe "upgrade" do
      it "does not show upgrade button when upgrade is not available" do
        pg.strand.update(label: "wait_servers")
        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_no_button "Start Upgrade"
      end

      it "does not show upgrade button when user has read only permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        pg_wo_permission.strand.update(label: "wait")
        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/upgrade"
        expect(page).to have_no_button "Start Upgrade"
      end

      it "shows upgrade button when user has edit permissions" do
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:edit"])
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_button "Start Upgrade"
      end

      it "shows the maintenance window in the upgrade steps" do
        pg.strand.update(label: "wait")
        pg.update(maintenance_window_start_at: 22, maintenance_window_days_bitmask: PostgresResource.maintenance_window_days_mask(["mon", "thu"]))
        visit "#{project.path}#{pg.path}/upgrade"

        expect(page).to have_content "Wait for the maintenance window"
        expect(page).to have_content "Mon, Thu, 22:00 - 00:00 (UTC)"
        expect(page).to have_no_content "Upgrade the read replicas"
      end

      it "adds a read replica step when the database has read replicas" do
        pg.strand.update(label: "wait")
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: Location::HETZNER_FSN1_ID,
          name: "pg-read-replica",
          target_vm_size: "standard-2",
          target_storage_size_gib: 128,
          parent_id: pg.id,
        )
        visit "#{project.path}#{pg.path}/upgrade"

        expect(page).to have_content "No maintenance window"
        expect(page).to have_content "Upgrade the read replicas"
      end

      it "starts the upgrade to the next version by default" do
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Your database can be upgraded to Postgres 17, 18, 19."
        click_button "Start Upgrade"
        expect(page).to have_content "Database upgrade to Postgres 17 is in progress"
        expect(page).to have_css("#upgrade-stage-start")
        expect(page).to have_flash_notice "Database upgrade started successfully"
        expect(pg.reload.target_version).to eq("17")
      end

      it "starts the upgrade to the selected version" do
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/upgrade"
        select "Postgres 18", from: "target_version"
        click_button "Start Upgrade"
        expect(page).to have_content "Database upgrade to Postgres 18 is in progress"
        expect(pg.reload.target_version).to eq("18")
      end

      it "shows upgrade progress when upgrade is in progress" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")

        pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").first&.update(label: "wait_for_maintenance_window")

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Database upgrade to Postgres 17 is in progress"
        expect(page).to have_css("#upgrade-stage-start")
      end

      it "shows database unavailability when upgrade is in progress" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        pg.strand.run

        pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").first&.update(label: "upgrade_standby")

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Database upgrade to Postgres 17 is in progress"
      end

      it "shows failed upgrade indication when upgrade fails" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        pg.strand.run

        pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").first&.update(label: "upgrade_failed")

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Database upgrade failed"
        expect(page).to have_css('[role="alert"]', text: "Database upgrade failed")
        expect(page).to have_no_css('[id^="upgrade-stage-"]')
        expect(page).to have_link "upgrade logs", href: "#{project.path}#{pg.path}/logs?stream_name=upgrade&server_role=&max_log_lines=500"
        expect(page).to have_no_button("Retry Upgrade")
      end

      it "shows no upgrade logs link once the logs of the failure are too old to query" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        failed_at = Time.now - Option::POSTGRES_LOG_MAX_AGE - 60 * 60
        Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_failed_at" => failed_at.strftime("%F %T.%6N %z")}])

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Database upgrade failed"
        expect(page).to have_no_link "upgrade logs"
      end

      it "shows that the upgrade is being canceled after the cancel request" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        st = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "pg_upgrade failed"}])
        Semaphore.incr(st.id, :cancel_upgrade)

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "The failed upgrade is being canceled. The database stays on Postgres 16."
        expect(page).to have_no_content "pg_upgrade failed"
        expect(page).to have_no_button "Cancel Upgrade"
        expect(page).to have_no_css('[id^="upgrade-stage-"]')
      end

      it "cancels a failed upgrade when user clicks on cancel upgrade button" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        st = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed")

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "To stay on Postgres 16, or to start again after you fix the cause, cancel the upgrade."
        click_button "Cancel Upgrade"
        expect(page).to have_flash_notice "The failed upgrade will be canceled in a few seconds"
        expect(page).to have_current_path "#{project.path}#{pg.path}/upgrade", ignore_query: true
        expect(Semaphore.where(strand_id: st.id, name: "cancel_upgrade").count).to eq(1)
      end

      it "does not show cancel upgrade button when user has read only permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        pg_wo_permission.strand.update(label: "wait")
        pg_wo_permission.update(target_version: "17")
        Strand.create(parent_id: pg_wo_permission.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed")

        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/upgrade"
        expect(page).to have_content "Database upgrade failed"
        expect(page).to have_no_button "Cancel Upgrade"
      end

      it "shows latest version message if the database is already on the latest version" do
        pg.strand.update(label: "wait")
        pg.update(target_version: PostgresResource::LATEST_VERSION)
        pg.representative_server.update(version: PostgresResource::LATEST_VERSION)
        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content "Your database is already on the latest version."
      end

      it "renders saved failure messages and details as escaped text" do
        pg.strand.update(label: "wait")
        pg.update(target_version: "17")
        pg.strand.run
        pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").first.update(
          label: "upgrade_failed",
          stack: [{"upgrade_error" => "The upgrade check failed: <script>alert(1)</script>.", "upgrade_error_details" => [{"Setting" => "<max_connections>", "Expected" => "at least 100"}]}],
        )

        visit "#{project.path}#{pg.path}/upgrade"

        within('[role="alert"]') do
          expect(page).to have_css("#upgrade-error", text: "The upgrade check failed: <script>alert(1)</script>.")
          expect(page).to have_content("Setting:")
          expect(page).to have_css("code", text: "<max_connections>", exact_text: true)
          expect(page).to have_css("code", text: "at least 100", exact_text: true)
          expect(page).to have_no_css("script")
          expect(page).to have_no_css("max_connections")
        end
        expect(page).to have_no_css("#flash-error")
        expect(page).to have_no_css('[id^="upgrade-stage-"]')
      end

      it "lets the user retry an eligible failed upgrade at its existing target version" do
        pg.strand.update(label: "wait")
        pg.representative_server.strand.update(label: "wait")
        pg.update(target_version: "17")
        workflow = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        visit "#{project.path}#{pg.path}/upgrade"
        click_button "Retry Upgrade"

        expect(page).to have_flash_notice("Database upgrade retry requested")
        expect(page).to have_content("Database upgrade to Postgres 17 is in progress")
        expect(page).to have_no_css('[role="alert"]')
        expect(page).to have_no_button("Retry Upgrade")
        expect(pg.reload.target_version).to eq("17")
        expect(workflow.semaphores_dataset.where(name: "retry_upgrade").count).to eq(1)
      end

      it "offers a cancel next to the retry of a retryable failed upgrade" do
        pg.strand.update(label: "wait")
        pg.representative_server.strand.update(label: "wait")
        pg.update(target_version: "17")
        workflow = Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content("After resolving the reported problem, retry the upgrade. To stay on Postgres 16 or to choose another version, cancel it.")
        expect(page).to have_button("Retry Upgrade")
        click_button "Cancel Upgrade"

        expect(page).to have_flash_notice "The failed upgrade will be canceled in a few seconds"
        expect(workflow.semaphores_dataset.where(name: "cancel_upgrade").count).to eq(1)
      end

      it "does not offer a retry while the primary is not ready, but keeps the retry advice" do
        pg.strand.update(label: "wait")
        pg.representative_server.strand.update(label: "unavailable")
        pg.update(target_version: "17")
        Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        visit "#{project.path}#{pg.path}/upgrade"
        expect(page).to have_content("After resolving the reported problem, retry the upgrade.")
        expect(page).to have_no_button("Retry Upgrade")
        expect(page).to have_button("Cancel Upgrade")
      end

      it "does not offer a retry to a read-only user" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        pg_wo_permission.strand.update(label: "wait")
        pg_wo_permission.representative_server.strand.update(label: "wait")
        pg_wo_permission.update(target_version: "17")
        Strand.create(parent_id: pg_wo_permission.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed",
          stack: [{"subject_id" => pg_wo_permission.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])

        visit "#{project_wo_permissions.path}#{pg_wo_permission.path}/upgrade"

        expect(page).to have_content("Preflight failed")
        expect(page).to have_no_button("Retry Upgrade")
      end

      it "shows correct error page if upgrade validation fails" do
        pg.strand.update(label: "wait")
        visit "#{project.path}#{pg.path}/upgrade"
        expect(page.title).to eq "Ubicloud - pg-with-permission"

        pg.update(target_version: "18")
        click_button "Start Upgrade"
        expect(page).to have_flash_error "Validation failed for following fields: needs_convergence"
        expect(page).to have_text "Database cluster is waiting for convergence, please wait for it to complete"
        expect(page).to have_current_path "#{project.path}#{pg.path}/upgrade", ignore_query: true
      end
    end
  end
end

# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "firewall" do
  let(:user) { create_account }

  let(:project) { user.create_project_with_default_policy("project-1") }

  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }

  let(:firewall) do
    Firewall.create(name: "dummy-fw", description: "dummy-fw", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)
  end

  let(:fw_wo_permission) {
    Firewall.create(name: "dummy-fw-2", description: "dummy-fw-2", location_id: Location::HETZNER_FSN1_ID, project_id: project_wo_permissions.id)
  }

  describe "unauthenticated" do
    it "can not list without login" do
      visit "/firewall"

      expect(page.title).to eq("Ubicloud - Login")
    end

    it "can not create without login" do
      visit "/firewall/create"

      expect(page.title).to eq("Ubicloud - Login")
    end
  end

  describe "authenticated" do
    before do
      login(user.email)
    end

    describe "list" do
      it "can list no firewalls" do
        visit "#{project.path}/firewall"

        expect(page.title).to eq("Ubicloud - Firewalls")
        expect(page).to have_content "No firewalls"

        click_link "Create Firewall"
        expect(page.title).to eq("Ubicloud - Create Firewall")
      end

      it "can not list firewalls when does not have permissions" do
        firewall
        fw_wo_permission
        visit "#{project.path}/firewall"

        expect(page.title).to eq("Ubicloud - Firewalls")
        expect(page).to have_content firewall.name
        expect(page).to have_no_content fw_wo_permission.name
      end

      it "does not show links to firewalls if user lacks Firewall:view access to them" do
        firewall
        fw = Firewall.create(name: "viewable-fw", description: "viewable-fw", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)

        visit "#{project.path}/firewall"
        link_texts = page.all("a").map(&:text)
        expect(link_texts).to include fw.name
        expect(link_texts).to include firewall.name
        expect(link_texts).to include "Create Firewall"

        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"], object_id: fw.id)
        page.refresh
        expect(page).to have_no_content firewall.name
        link_texts = page.all("a").map(&:text)
        expect(link_texts).to include fw.name
        expect(link_texts).not_to include "Create Firewall"

        click_link fw.name
        expect(page).to have_no_content "Delete firewall"
        expect(page.body).not_to include "form-fw-create-rule"

        fw.add_firewall_rule(cidr: "127.0.0.1")
        fw.add_private_subnet(net6: "::0/24", net4: "127.0.0.0/24", name: "dummy-ps", location_id: Location[name: "hetzner-hel1"].id, project_id: project.id)

        page.refresh
        expect(page.body).not_to include "private_subnet_id"
        expect(page.body).not_to include "/detach-subnet\""
        expect(page.body).not_to include "form-fw-create-rule-"
        expect(page.body).not_to include "/firewall-rule/"
      end

      it "only shows New Firewall link on empty page if user has Firewall:create access" do
        visit "#{project.path}/firewall"
        expect(page.all("a").map(&:text)).to include "Create Firewall"
        expect(page).to have_content "Get started by creating a new firewall."
        expect(page).to have_no_content "You don't have permission to create firewalls."

        AccessControlEntry.dataset.destroy
        page.refresh
        expect(page.all("a").map(&:text)).not_to include "Create Firewall"
        expect(page).to have_content "You don't have permission to create firewalls."
        expect(page).to have_no_content "Get started by creating a new firewall."
      end
    end

    describe "create" do
      it "can create new firewall" do
        project
        visit "#{project.path}/firewall/create"

        expect(page.title).to eq("Ubicloud - Create Firewall")
        name = "dummy-fw"
        fill_in "Name", with: name
        fill_in "Description", with: name

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' is created")
        expect(Firewall.count).to eq(1)
        expect(Firewall.first.project_id).to eq(project.id)
      end

      it "can create new firewall with private subnet" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject

        visit "#{project.path}/firewall/create"

        expect(page.title).to eq("Ubicloud - Create Firewall")
        name = "dummy-fw-1"
        fill_in "Name", with: name
        fill_in "Description", with: name
        select ps.name, from: "private_subnet_id"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - #{name}")
        expect(page).to have_flash_notice("'#{name}' is created")
        fw = Firewall[name:]
        expect(fw.private_subnets.first.id).to eq(ps.id)

        visit "#{project.path}#{ps.path}/networking"
        expect(page).to have_content name

        visit "#{project.path}#{fw.path}"
        within("#firewall-submenu") { click_link "Networking" }
        expect(page).to have_content ps.name
      end

      it "can not create firewall with invalid name" do
        project
        visit "#{project.path}/firewall/create"

        expect(page.title).to eq("Ubicloud - Create Firewall")

        fill_in "Name", with: "invalid name"

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create Firewall")
        expect(page).to have_content "Name must only contain"
        expect((find_field name: "name")["value"]).to eq("invalid name")
      end

      it "can not create firewall in a project when does not have permissions" do
        project_wo_permissions
        visit "#{project_wo_permissions.path}/firewall/create"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "cannot create firewall when location not exist" do
        visit "#{project.path}/firewall/create"

        fill_in "Name", with: "dummy-fw"
        choose option: Location::HETZNER_FSN1_UBID
        Location[Location::HETZNER_FSN1_ID].destroy

        click_button "Create"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "show" do
      it "can show firewall details" do
        firewall
        visit "#{project.path}/firewall"

        expect(page.title).to eq("Ubicloud - Firewalls")
        expect(page).to have_content firewall.name

        click_link firewall.name, href: "#{project.path}#{firewall.path}"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_content firewall.name
      end

      it "raises forbidden when does not have permissions" do
        visit "#{project_wo_permissions.path}#{fw_wo_permission.path}"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "raises not found when firewall not exists" do
        visit "#{project.path}/location/eu-central-h1/firewall/08s56d4kaj94xsmrnf5v5m3mav"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "subnets" do
      it "can show" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        firewall.associate_with_private_subnet(ps)

        visit "#{project.path}#{firewall.path}/networking"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_content ps.name
      end

      it "can attach subnet" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject

        visit "#{project.path}#{firewall.path}/networking"
        select ps.name, from: "private_subnet_id"
        click_button "Attach"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Private subnet #{ps.name} is attached to the firewall")
        expect(firewall.private_subnets_dataset.count).to eq(1)

        visit "#{project.path}#{firewall.path}/networking"
        expect(page).to have_content ps.name

        visit "#{project.path}#{ps.path}/networking"
        expect(page).to have_content firewall.name
      end

      it "can not attach subnet when it does not exist" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        visit "#{project.path}#{firewall.path}/networking"
        select "dummy-ps-1", from: "private_subnet_id"
        ps.destroy
        click_button "Attach"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_error("Validation failed for following fields: private_subnet_id")
        expect(page).to have_content("Private subnet with the given id \"#{ps.ubid}\" and the location \"eu-central-h1\" is not found")
        expect(firewall.private_subnets_dataset.count).to eq(0)
      end

      it "can detach subnet" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1111", location_id: Location::HETZNER_FSN1_ID).subject
        expect(page).to have_no_content ps.name

        firewall.associate_with_private_subnet(ps)

        visit "#{project.path}#{firewall.path}/networking"
        click_button "Detach"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Private subnet #{ps.name} is detached from the firewall")
        expect(firewall.private_subnets_dataset.count).to eq(0)

        visit "#{project.path}#{ps.path}"
        expect(page).to have_no_content firewall.name
      end

      it "can not detach subnet when it does not exist" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        visit "#{project.path}#{firewall.path}/networking"
        select "dummy-ps-1", from: "private_subnet_id"
        click_button "Attach"

        visit "#{project.path}#{firewall.path}/networking"
        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        ps.destroy
        expect(firewall.private_subnets_dataset.count).to eq(0)
        click_button "Detach"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_error("Validation failed for following fields: private_subnet_id")
        expect(page).to have_content("Private subnet with the given id \"#{ps.ubid}\" and the location \"eu-central-h1\" is not found")
        expect(firewall.private_subnets_dataset.count).to eq(0)
      end
    end

    describe "rules" do
      %w[TCP UDP].freeze.each do |protocol|
        it "can add using custom address and #{protocol} port" do
          visit "#{project.path}#{firewall.path}/networking"
          click_link "Add Firewall Rule"

          within("#port-type") { select "Custom #{protocol}" }
          fill_in "Start Port", with: "80"
          fill_in "End Port (optional)", with: "82"
          within("#source-type") { select "Custom" }
          fill_in "Source IP Address Range (CIDR)", with: "1.1.1.1"
          click_button "Add Firewall Rule"

          expect(page.title).to eq("Ubicloud - #{firewall.name}")
          expect(page).to have_flash_notice("Firewall rule is created")
          expect(page.all("#firewall-rules td").map(&:text)).to eq ["1.1.1.1", "#{protocol}: 80..82", "", "", ""]

          expect(firewall.firewall_rules_dataset.count).to eq(1)
          rule = firewall.firewall_rules_dataset.first
          expect(rule.firewall_id).to eq firewall.id
          expect(rule.cidr.to_s).to eq "1.1.1.1/32"
          expect(rule.port_range.to_range).to eq 80...83
          expect(rule.protocol).to eq protocol.downcase
          expect(rule.description).to be_nil

          find("#edit-#{rule.ubid}").click
          fill_in "Source IP Address Range (CIDR)", with: "1234::5678/128"
          click_button "Edit Firewall Rule"
          expect(page).to have_flash_notice("Firewall rule updated")
          expect(page.all("#firewall-rules td").map(&:text)).to eq ["1234::5678", "#{protocol}: 80..82", "", "", ""]

          expect(firewall.firewall_rules_dataset.count).to eq(1)
          rule = firewall.firewall_rules_dataset.first
          expect(rule.firewall_id).to eq firewall.id
          expect(rule.cidr.to_s).to eq "1234::5678/128"
          expect(rule.port_range.to_range).to eq 80...83
          expect(rule.protocol).to eq protocol.downcase
          expect(rule.description).to be_nil
        end

        it "can add using custom address and all #{protocol} ports" do
          visit "#{project.path}#{firewall.path}/networking"
          click_link "Add Firewall Rule"

          within("#port-type") { select "All #{protocol}" }
          within("#source-type") { select "Custom" }
          fill_in "Source IP Address Range (CIDR)", with: "1.1.1.1"
          click_button "Add Firewall Rule"

          expect(page.title).to eq("Ubicloud - #{firewall.name}")
          expect(page).to have_flash_notice("Firewall rule is created")
          expect(page.all("#firewall-rules td").map(&:text)).to eq ["1.1.1.1", "All #{protocol}", "", "", ""]

          expect(firewall.firewall_rules_dataset.count).to eq(1)
          rule = firewall.firewall_rules_dataset.first
          expect(rule.firewall_id).to eq firewall.id
          expect(rule.cidr.to_s).to eq "1.1.1.1/32"
          expect(rule.port_range.to_range).to eq 0...65536
          expect(rule.protocol).to eq protocol.downcase
          expect(rule.description).to be_nil

          find("#edit-#{rule.ubid}").click
          fill_in "Source IP Address Range (CIDR)", with: "1234::5678/128"
          click_button "Edit Firewall Rule"
          expect(page).to have_flash_notice("Firewall rule updated")
          expect(page.all("#firewall-rules td").map(&:text)).to eq ["1234::5678", "All #{protocol}", "", "", ""]

          expect(firewall.firewall_rules_dataset.count).to eq(1)
          rule = firewall.firewall_rules_dataset.first
          expect(rule.firewall_id).to eq firewall.id
          expect(rule.cidr.to_s).to eq "1234::5678/128"
          expect(rule.port_range.to_range).to eq 0...65536
          expect(rule.protocol).to eq protocol.downcase
          expect(rule.description).to be_nil
        end
      end

      it "can add with description" do
        visit "#{project.path}#{firewall.path}/firewall-rule"

        select "SSH"
        select "All IPv6"
        fill_in "Rule Description", with: "my desc"
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule is created")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["All IPv6", "SSH", "my desc", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq "::/0"
        expect(rule.port_range.to_range).to eq 22...23
        expect(rule.description).to eq "my desc"

        find("#edit-#{rule.ubid}").click
        click_button "Edit Firewall Rule"
        expect(page).to have_flash_notice("Firewall rule updated")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["All IPv6", "SSH", "my desc", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq "::/0"
        expect(rule.port_range.to_range).to eq 22...23
        expect(rule.description).to eq "my desc"
      end

      it "can add using private subnet IPv4" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        visit "#{project.path}#{firewall.path}/firewall-rule"

        select "HTTPS"
        select "Private Subnet IPv4"
        select "dummy-ps-1"
        fill_in "Rule Description", with: "my desc"
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule is created")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["IPv4 Subnet: dummy-ps-1", "HTTPS", "my desc", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq ps.net4.to_s
        expect(rule.port_range.to_range).to eq 443...444
        expect(rule.description).to eq "my desc"

        find("#edit-#{rule.ubid}").click
        click_button "Edit Firewall Rule"
        expect(page).to have_flash_notice("Firewall rule updated")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["IPv4 Subnet: dummy-ps-1", "HTTPS", "my desc", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq ps.net4.to_s
        expect(rule.port_range.to_range).to eq 443...444
        expect(rule.description).to eq "my desc"
      end

      it "can add using private subnet IPv6" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        visit "#{project.path}#{firewall.path}/firewall-rule"

        select "PostgreSQL"
        select "Private Subnet IPv6"
        select "dummy-ps-1"
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule is created")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["IPv6 Subnet: dummy-ps-1", "PostgreSQL", "", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq ps.net6.to_s
        expect(rule.port_range.to_range).to eq 5432...5433
        expect(rule.description).to be_nil

        find("#edit-#{rule.ubid}").click
        click_button "Edit Firewall Rule"
        expect(page).to have_flash_notice("Firewall rule updated")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["IPv6 Subnet: dummy-ps-1", "PostgreSQL", "", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.firewall_id).to eq firewall.id
        expect(rule.cidr.to_s).to eq ps.net6.to_s
        expect(rule.port_range.to_range).to eq 5432...5433
        expect(rule.description).to be_nil
      end

      it "can not add rule when it is invalid" do
        visit "#{project.path}#{firewall.path}/firewall-rule"

        within("#port-type") { select "Custom TCP" }
        fill_in "Start Port", with: "80"
        within("#source-type") { select "Custom" }
        fill_in "Source IP Address Range (CIDR)", with: "invalid"
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_content "Invalid CIDR"

        fill_in "Start Port", with: "65536"
        fill_in "Source IP Address Range (CIDR)", with: "1.1.1.1"
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_error "Validation failed for following fields: port_range"

        expect(firewall.firewall_rules_dataset.count).to eq(0)
      end

      it "can add udp rule" do
        visit "#{project.path}#{firewall.path}/firewall-rule"

        within("#port-type") { select "Custom UDP" }
        fill_in "Start Port", with: "53"
        within("#source-type") { select "All IPv4" }
        click_button "Add Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule is created")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["All IPv4", "UDP: 53", "", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule = firewall.firewall_rules_dataset.first
        expect(rule.cidr.to_s).to eq "0.0.0.0/0"
        expect(rule.port_range.to_range).to eq 53...54
        expect(rule.protocol).to eq "udp"
      end

      it "can edit rule" do
        firewall.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(80..80))
        rule = firewall.firewall_rules_dataset.first
        ubid = rule.ubid

        visit "#{project.path}#{firewall.path}/networking"
        find("#edit-#{ubid}").click

        select "pgBouncer"
        within("#source-type") { select "Custom" }
        fill_in "Source IP Address Range (CIDR)", with: "invalid"
        fill_in "Rule Description", with: "my desc"
        click_button "Edit Firewall Rule"
        expect(page).to have_flash_error("Validation failed for following fields: cidr")
        expect(page).to have_content "Invalid CIDR"

        select "All IPv4"
        click_button "Edit Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule updated")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["All IPv4", "pgBouncer", "my desc", "", ""]

        expect(firewall.firewall_rules_dataset.count).to eq(1)
        rule.refresh
        expect(rule.cidr.to_s).to eq "0.0.0.0/0"
        expect(rule.port_range.to_range).to eq 6432...6433
        expect(rule.description).to eq "my desc"
      end

      it "can clear the description of a rule" do
        firewall.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(80..80), description: "my desc")
        rule = firewall.firewall_rules_dataset.first

        visit "#{project.path}#{firewall.path}/networking"
        find("#edit-#{rule.ubid}").click

        fill_in "Rule Description", with: ""
        click_button "Edit Firewall Rule"

        expect(page).to have_flash_notice("Firewall rule updated")
        expect(rule.reload.description).to be_nil
      end

      it "can edit rule to change protocol to udp" do
        firewall.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(53..53))
        rule = firewall.firewall_rules_dataset.first

        visit "#{project.path}#{firewall.path}/networking"
        find("#edit-#{rule.ubid}").click

        select "Custom UDP"
        within("#source-type") { select "All IPv4" }
        click_button "Edit Firewall Rule"

        expect(page.title).to eq("Ubicloud - #{firewall.name}")
        expect(page).to have_flash_notice("Firewall rule updated")
        expect(page.all("#firewall-rules td").map(&:text)).to eq ["All IPv4", "UDP: 53", "", "", ""]

        rule.refresh
        expect(rule.protocol).to eq "udp"
      end

      it "can delete rule" do
        rule = firewall.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(80..80))

        visit "#{project.path}#{firewall.path}/networking"

        find("#fwr-delete-#{rule.ubid} .delete-btn").click
        expect(page).to have_flash_notice("Firewall rule deleted")
        expect(firewall.firewall_rules_dataset.count).to eq(0)

        visit "#{project.path}#{firewall.path}"
        expect(page).to have_no_content "1.0.0.0/8"
      end

      it "accepts delete rule if it's already deleted" do
        firewall.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(80..80))

        visit "#{project.path}#{firewall.path}/networking"

        rule_ubid = firewall.firewall_rules.first.ubid
        firewall.remove_firewall_rule(firewall.firewall_rules.first)

        find("#fwr-delete-#{rule_ubid} .delete-btn").click
        expect(page.status_code).to eq 404
        expect(firewall.firewall_rules_dataset.count).to eq(0)
      end

      it "does not show actions that require edit permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])
        ps = Prog::Vnet::SubnetNexus.assemble(project_wo_permissions.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject
        fw_wo_permission.associate_with_private_subnet(ps)
        fw_wo_permission.insert_firewall_rule("1.0.0.0/8", Sequel.pg_range(0..65535))

        visit "#{project_wo_permissions.path}#{fw_wo_permission.path}/networking"
        expect(page.title).to eq "Ubicloud - dummy-fw-2"
        expect(page.all("#fw-private-subnets a").to_a).to eq []

        expect(page).to have_no_content "Add Firewall Rule"
        expect(page.all("#firewall-rules th").map(&:text)).to eq ["Source", "Destination Ports", "Rule Description"]
        expect(page).to have_no_content "Detach"
        expect(page.body).not_to include "fw-create-rule"
        expect(page.body).not_to include "fwr-delete"
        expect(page.body).not_to include "fw-attach"
      end
    end

    describe "rename" do
      it "can rename firewall" do
        old_name = firewall.name
        visit "#{project.path}#{firewall.path}/settings"
        fill_in "name", with: "new-name%"
        click_button "Rename"
        expect(page).to have_flash_error("Validation failed for following fields: name")
        expect(page).to have_content("Name must only contain lowercase letters, numbers, and hyphens and have max length 63.")
        expect(firewall.reload.name).to eq old_name

        fill_in "name", with: "new-name"
        click_button "Rename"
        expect(page).to have_flash_notice("Name updated")
        expect(firewall.reload.name).to eq "new-name"
        expect(page).to have_content("new-name")
      end

      it "does not show rename option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])
        visit "#{project_wo_permissions.path}#{fw_wo_permission.path}/settings"
        expect(page).to have_no_content("Rename")
      end
    end

    describe "update description" do
      it "can update firewall description" do
        visit "#{project.path}#{firewall.path}/settings"
        fill_in "description", with: "new-description"
        click_button "Update Description"
        expect(page).to have_flash_notice("Description updated")
        expect(firewall.reload.description).to eq "new-description"

        # Test updating when description doesn't change
        fill_in "description", with: "new-description"
        click_button "Update Description"
        expect(page).to have_flash_notice("Description unchanged")
        expect(firewall.reload.description).to eq "new-description"
      end

      it "does not show update description option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])
        visit "#{project_wo_permissions.path}#{fw_wo_permission.path}/settings"
        expect(page).to have_no_content("Update Description")
      end
    end

    describe "delete" do
      it "can delete firewall" do
        visit "#{project.path}#{firewall.path}"
        within("#firewall-submenu") { click_link "Settings" }

        click_button "Delete"
        expect(page).to have_flash_notice("Firewall deleted")
        expect(Firewall.count).to eq(0)
      end

      it "can not delete firewall when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])

        visit "#{project_wo_permissions.path}#{fw_wo_permission.path}/settings"
        expect(page.title).to eq "Ubicloud - dummy-fw-2"

        expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
      end
    end
  end
end

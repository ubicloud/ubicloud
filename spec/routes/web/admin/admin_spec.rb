# frozen_string_literal: true

require_relative "spec_helper"
require "stripe"

RSpec.describe CloverAdmin do
  def object_data
    page.all(".object-table tbody tr").to_h { it.all("td").map(&:text) }.transform_keys(&:to_sym).except(:created_at)
  end

  def page_data
    page.all(".page-table tbody tr").map do
      tds = it.all("td").map(&:text)
      tds.delete_at(-4)
      tds
    end
  end

  before do
    admin_account_setup_and_login
  end

  let(:vm_pool) do
    vp = VmPool.create(
      size: 3,
      vm_size: "standard-2",
      boot_image: "img",
      location_id: Location::HETZNER_FSN1_ID,
      storage_size_gib: 86,
    )
    Strand.create(prog: "Vm::VmPool", label: "create_new_vm") { it.id = vp.id }
    vp
  end

  it "allows searching by ubid and navigating to related objects" do
    expect(page.title).to eq "Ubicloud Admin"

    account = create_account
    fill_in "UBID, UUID, or prefix:term", with: account.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(object_data).to eq(email: "user@example.com", name: "", project_limit: "10", status_id: "2", suspended_at: "")

    project = account.projects.first
    click_link project.name
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"
    expect(object_data).to eq(billable: "true", billing_info_id: "", cutoff_at: "", feature_flags: "{}", gcp_dedicated_subnet_vpcs: "false", name: "Default", reputation: "new", visible: "true")

    subject_tag = project.subject_tags.first
    click_link subject_tag.name
    expect(page.title).to eq "Ubicloud Admin - SubjectTag #{subject_tag.ubid}"
    expect(object_data).to eq(name: "Admin", project_id: "Default")

    # Column Link
    click_link project.name
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"
  end

  it "allows searching by uuid" do
    expect(page.title).to eq "Ubicloud Admin"

    account = create_account
    fill_in "UBID, UUID, or prefix:term", with: account.id
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(object_data).to eq(email: "user@example.com", name: "", project_limit: "10", status_id: "2", suspended_at: "")

    fill_in "UBID, UUID, or prefix:term", with: "fed39539-ffe4-417d-9b8a-9a41ff7d4ad2"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_flash_error(/Use prefix:term syntax to search/)
  end

  it "searches by account email with prefix and redirects for single result" do
    account = create_account

    fill_in "UBID, UUID, or prefix:term", with: "ac:user@example.com"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
  end

  it "searches by account name with prefix and redirects for single result" do
    account = create_account
    account.update(name: "UniqueTestName")

    fill_in "UBID, UUID, or prefix:term", with: "ac:UniqueTestName"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
  end

  it "searches case-insensitively" do
    account = create_account
    account.update(name: "UniqueTestName")

    fill_in "UBID, UUID, or prefix:term", with: "ac:uniquetestname"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
  end

  it "searches by vm name with prefix and redirects for single result" do
    project = Project.create(name: "Default")
    vm = Prog::Vm::Nexus.assemble("dummy key", project.id, name: "unique-vm-search").subject

    fill_in "UBID, UUID, or prefix:term", with: "vm:unique-vm-search"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
  end

  it "searches by vm host sshable host with prefix and redirects for single result" do
    vm_host = create_vm_host
    vm_host.sshable.update(host: "unique-host-search.example.com")

    fill_in "UBID, UUID, or prefix:term", with: "vh:unique-host-search"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vm_host.ubid}"
  end

  it "searches by vm host provider server identifier with prefix and redirects for single result" do
    vm_host = create_vm_host
    HostProvider.create do
      it.id = vm_host.id
      it.server_identifier = "unique-server-id-123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end

    fill_in "UBID, UUID, or prefix:term", with: "vh:unique-server-id-123"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vm_host.ubid}"
  end

  it "searches by postgres resource name with prefix and redirects for single result" do
    project = Project.create(name: "Default")
    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "unique-pg-search",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    ).subject

    fill_in "UBID, UUID, or prefix:term", with: "pg:unique-pg-search"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg.ubid}"
  end

  it "searches by github installation name with prefix and redirects for single result" do
    ins = GithubInstallation.create(name: "unique-gh-install", installation_id: 999, type: "User")

    fill_in "UBID, UUID, or prefix:term", with: "g1:unique-gh-install"
    click_button "Show Object"
    expect(page).to have_current_path("/model/GithubInstallation/#{ins.ubid}")
  end

  it "searches by invoice number with prefix and redirects for single result" do
    project = Project.create(name: "Default")
    invoice = Invoice.create(
      project_id: project.id,
      invoice_number: "2512-searchtest-01",
      content: {billing_info: {country: "NL"}, cost: 1.0, subtotal: 1.0},
      status: "unpaid",
      begin_time: Time.now,
      end_time: Time.now + 30 * 24 * 60 * 60,
    )

    fill_in "UBID, UUID, or prefix:term", with: "1v:2512-searchtest-01"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Invoice #{invoice.ubid}"
  end

  it "searches by billing info stripe_id with prefix and redirects for single result" do
    bi = BillingInfo.create(stripe_id: "cs_unique_search_test")

    fill_in "UBID, UUID, or prefix:term", with: "b1:cs_unique_search_test"
    click_button "Show Object"
    expect(page).to have_current_path("/model/BillingInfo/#{bi.ubid}")
  end

  it "shows multiple results from same model" do
    account1 = create_account("test1@example.com")
    account2 = create_account("test2@example.com")

    fill_in "UBID, UUID, or prefix:term", with: "ac:example.com"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_css("#search-results")
    expect(page).to have_link(account1.admin_label)
    expect(page).to have_link(account2.admin_label)
  end

  it "searches with multiple comma-separated terms" do
    account1 = create_account("alice@example.com")
    account2 = create_account("bob@test.com")

    fill_in "UBID, UUID, or prefix:term", with: "ac:alice@example.com,bob@test.com"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_link(account1.admin_label)
    expect(page).to have_link(account2.admin_label)
  end

  it "shows truncation warning when a model has more than 10 results" do
    11.times { |i| GithubInstallation.create(name: "trunctest-#{i}", installation_id: 800 + i, type: "User") }

    fill_in "UBID, UUID, or prefix:term", with: "g1:trunctest"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_content "Results are truncated"
  end

  it "shows error for unknown search prefix" do
    fill_in "UBID, UUID, or prefix:term", with: "xx:something"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_flash_error(/Unknown prefix: xx/)
  end

  it "shows error for search without prefix" do
    fill_in "UBID, UUID, or prefix:term", with: "no-prefix-term"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_flash_error(/Use prefix:term syntax to search/)
  end

  it "shows no results for unmatched search term with prefix" do
    fill_in "UBID, UUID, or prefix:term", with: "vm:nonexistent-thing-xyz"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_content "No results found"
  end

  it "allows browsing by class" do
    account = create_account
    AccountIdentity.create(account_id: account.id, provider: "github", uid: "789")
    project = account.projects.first
    page.refresh
    click_link "Project"
    click_link project.name
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"

    click_link account.email
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
  end

  it "allows browsing all classes" do
    classes = Sequel::Model.subclasses.map { [it, it.subclasses] }.flatten.select { it < ResourceMethods::InstanceMethods }.sort_by(&:name)
    classes.each do |cls|
      visit "/model/#{cls.name}"
      expect(page.status_code).to eq 200
      expect(page.title).to eq "Ubicloud Admin - #{cls.name}"
    end
  end

  it "allows browsing by class when using Autoforme" do
    project = Project.create(name: "Default")
    vm = Prog::Vm::Nexus.assemble("dummy key", project.id, name: "my-vm").subject
    click_link "Vm"
    expect(page.title).to eq "Ubicloud Admin - Vm - Browse"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["my-vm", "creating", "Default", "", "hetzner-fsn1", "x64", "ubuntu-noble", "standard", "2", "", vm.created_at.to_s]

    click_link vm.name
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    path = page.current_path

    firewall = vm.firewalls.first
    click_link firewall.name
    expect(page.title).to eq "Ubicloud Admin - Firewall #{firewall.ubid}"

    visit path
    within(".associations") { click_link project.name }
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"

    visit path
    within(".associations") { click_link "hetzner-fsn1" }
    expect(page.title).to eq "Ubicloud Admin - Location #{Location::HETZNER_FSN1_UBID}"
  end

  it "allows searching by class when using Autoforme" do
    project = Project.create(name: "Test")
    firewall = Firewall.create(name: "fw", project_id: project.id, location_id: Location::HETZNER_FSN1_ID)
    click_link "Firewall"
    click_link "Search"
    expect(page.title).to eq "Ubicloud Admin - Firewall - Search"

    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["fw", "Test", "hetzner-fsn1", "Default firewall"]

    click_link "Search"
    fill_in "Name", with: "fw2"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq []

    click_link "Search"
    fill_in "Name", with: "fw"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["fw", "Test", "hetzner-fsn1", "Default firewall"]

    path = page.current_url
    click_link firewall.name
    expect(page.title).to eq "Ubicloud Admin - Firewall #{firewall.ubid}"

    visit path
    click_link project.name
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"

    visit path
    click_link "hetzner-fsn1"
    expect(page.title).to eq "Ubicloud Admin - Location #{Location::HETZNER_FSN1_UBID}"

    vmh = Prog::Vm::HostNexus.assemble("1.1.0.0", location_id: Location::HETZNER_FSN1_ID, family: "standard").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    click_link "Ubicloud Admin"
    click_link "VmHost"
    click_link "Search"

    select "standard", from: "Family"
    fill_in "Provider", with: "hetz"
    fill_in "Sshable", with: "1.0"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [vmh.ubid, "1.1.0.0", "unprepared", "", "hetzner-fsn1", "", "hetzner", "standard", "", "0"]

    vm = Prog::Vm::Nexus.assemble("k y", project.id, unix_user: "ubi", name: "vm1", location_id: Location::HETZNER_FSN1_ID, boot_image: "github-ubuntu-2204", size: "standard-2", arch: "x64").subject
    click_link "Ubicloud Admin"
    click_link "Vm"
    click_link "Search"

    select "x64", from: "Arch"
    fill_in "Project", with: project.ubid
    fill_in "Created at", with: vm.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["vm1", "creating", "Test", "", "hetzner-fsn1", "x64", "github-ubuntu-2204", "standard", "2", "", vm.created_at.to_s]

    GithubInstallation.create(name: "ins1", installation_id: 1, type: "Organization", allocator_preferences: {family_filter: nil})
    ins2 = GithubInstallation.create(name: "ins2", installation_id: 2, type: "Organization", allocator_preferences: {"family_filter" => ["standard", "premium"]})
    ins3 = GithubInstallation.create(name: "ins3", installation_id: 3, type: "User", allocator_preferences: {"family_filter" => ["standard"]})
    runner = Prog::Github::GithubRunnerNexus.assemble(ins2, repository_name: "ubicloud/test", label: "ubicloud").subject
    GithubRunner.create(installation_id: ins2.id, repository_name: "ubicloud/test", label: "ubicloud")
    click_link "Ubicloud Admin"
    click_link "GithubInstallation"
    click_link "Search"
    path = page.current_path
    select "True", from: "Premium enabled"
    fill_in "Allocator preferences", with: "premium"
    fill_in "Created at", with: ins2.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["ins2", "2", "Organization", "true", "true", ins2.created_at.to_s, "{\"family_filter\" => [\"standard\", \"premium\"]}"]

    visit path
    select "False", from: "Premium enabled"
    select "User", from: "Type"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["ins3", "3", "User", "true", "false", ins3.created_at.to_s, "{\"family_filter\" => [\"standard\"]}"]

    click_link "Ubicloud Admin"
    click_link "GithubRunner"
    click_link "Search"

    fill_in "Repository name", with: "ubicloud"
    fill_in "Strand label", with: "start"
    fill_in "Installation", with: ins2.ubid
    fill_in "Created at", with: ins2.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [runner.ubid, "ubicloud/test", "ubicloud", "start", runner.created_at.to_s]

    account = create_account
    AccountIdentity.create(account_id: account.id, provider: "github", uid: "789")
    click_link "Ubicloud Admin"
    click_link "Account"
    click_link "Search"

    select "True", from: "Suspended"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq []

    click_link "Search"
    fill_in "Email", with: "example"
    fill_in "Created at", with: account.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["", "user@example.com", "2", "github", account.created_at.to_s, ""]

    click_link "Search"
    select "github", from: "Providers"
    select "False", from: "Suspended"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["", "user@example.com", "2", "github", account.created_at.to_s, ""]

    click_link "Ubicloud Admin"
    click_link "Strand"
    click_link "Search"
    fill_in "Prog", with: "Vm::Metal::Nexus"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [vm.ubid, "Vm::Metal::Nexus", "start", vm.strand.schedule.to_s, "0"]

    click_link "Ubicloud Admin"
    click_link "Project"
    click_link "Search"

    select "new", from: "Reputation"
    fill_in "Name", with: "Def"
    fill_in "Created at", with: project.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["Default", "new", "", project.created_at.to_s]

    invoice = Invoice.create(
      project_id: project.id,
      invoice_number: "2512-f859vb27-01",
      content: {billing_info: {country: "NL"}, cost: 1.652, subtotal: 2.6530000000000005},
      begin_time: "2024-11-01 00:00:00",
      end_time: "2024-12-01 00:00:00",
    )

    click_link "Ubicloud Admin"
    click_link "Invoice"
    click_link "Search"
    fill_in "Project", with: project.ubid
    select "unpaid", from: "Status"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [invoice.invoice_number, "Test", "unpaid", "$2.65", "$1.65"]

    click_link "Search"
    fill_in "Project", with: "a" * 30
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq []
  end

  it "allows navigating from object to assoc table" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-inst", type: "User", allocator_preferences: {})
    runner = Prog::Github::GithubRunnerNexus.assemble(ins, repository_name: "ubicloud/test", label: "ubicloud").subject

    visit "/model/GithubInstallation/#{ins.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{ins.ubid}"

    within(".association", text: "runners") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - GithubRunner - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [runner.ubid, "ubicloud/test", "ubicloud", "start", runner.created_at.to_s]

    repo = runner.repository
    visit "/model/GithubRepository/#{repo.ubid}"
    within(".association", text: "runners") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - GithubRunner - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [runner.ubid, "ubicloud/test", "ubicloud", "start", runner.created_at.to_s]

    project = Project.create(name: "assoc-table-test")
    vm = Prog::Vm::Nexus.assemble("k y", project.id, name: "assoc-table-vm").subject

    visit "/model/Project/#{project.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"

    within(".association", text: "vms") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - Vm - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["assoc-table-vm", "creating", "assoc-table-test", "", "hetzner-fsn1", "x64", "ubuntu-noble", "standard", "2", "", vm.created_at.to_s]

    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "assoc-table-pg",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    ).subject

    visit "/model/Project/#{project.ubid}"
    within(".association", text: "postgres_resources") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - PostgresResource - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "assoc-table-pg", "assoc-table-test", "hetzner-fsn1", "standard-2", "64", "none", "18", "", pg.created_at.to_s,
    ]

    server = pg.servers.first
    visit "/model/PostgresResource/#{pg.ubid}"
    within(".association", text: "servers") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - PostgresServer - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      server.ubid, server.vm.ubid, "assoc-table-pg", "push", "ready", "18", "true", server.created_at.to_s,
    ]

    vm_host = create_vm_host
    boot_image = BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14)
    visit "/model/VmHost/#{vm_host.ubid}"
    within(".association", text: "boot_images") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - BootImage - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "ubuntu-jammy", "20220202", vm_host.ubid, "14", "", boot_image.created_at.to_s,
    ]

    vm.update(vm_host_id: vm_host.id)
    visit "/model/VmHost/#{vm_host.ubid}"
    within(".association", text: "vms") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - Vm - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "assoc-table-vm", "creating", "assoc-table-test", vm_host.ubid, "hetzner-fsn1", "x64", "ubuntu-noble", "standard", "2", "", vm.created_at.to_s,
    ]

    strand = vm.strand
    child_strand = Strand.create(prog: "Test", label: "start", parent_id: strand.id)
    visit "/model/Strand/#{strand.ubid}"
    within(".association", text: "children") { click_link "(table)" }
    expect(page.title).to eq "Ubicloud Admin - Strand - Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      child_strand.ubid, "Test", "start", child_strand.schedule.to_s, "0",
    ]
  end

  it "shows association count in heading" do
    project = Project.create(name: "assoc-count-test")
    SshPublicKey.create(name: "key-0", public_key: "k v", project_id: project.id)

    visit "/model/Project/#{project.ubid}"
    within(".association", text: "ssh_public_keys") do
      expect(find("h3").text).to eq "ssh_public_keys"
      expect(page.all("ul li").length).to eq 1
    end

    SshPublicKey.create(name: "key-1", public_key: "k v", project_id: project.id)
    page.refresh
    within(".association", text: "ssh_public_keys") do
      expect(find("h3").text).to eq "ssh_public_keys (2)"
      expect(page.all("ul li").length).to eq 2
      expect(page).to have_no_css("details")
    end

    Array.new(9) { |i| SshPublicKey.create(name: "key-#{i + 2}", public_key: "k v", project_id: project.id) }
    page.refresh
    within(".association", text: "ssh_public_keys") do
      expect(find("details summary h3").text).to eq "ssh_public_keys (11)"
      expect(page.all("details:not([open]) ul li", visible: :all).length).to eq 11
    end

    Array.new(90) { |i| SshPublicKey.create(name: "key-#{i + 11}", public_key: "k v", project_id: project.id) }
    page.refresh
    within(".association", text: "ssh_public_keys") do
      expect(find("details summary h3").text).to eq "ssh_public_keys (100+)"
      expect(page.all("details ul li", visible: :all).length).to eq 101
    end
  end

  it "handles basic pagination when browsing by class" do
    project_id = Project.create(name: "test").id
    keys = Array.new(101) { |i| SshPublicKey.create(name: "key-#{i}", public_key: "k v", project_id:) }
    page.refresh
    click_link "SshPublicKey"
    found_keys = page.all("#object-list a").map(&:text)

    click_link "More"
    found_keys.concat(page.all("#object-list a").map(&:text))

    expect(keys.map(&:name) - found_keys).to eq []
    key = SshPublicKey.last
    click_link key.name
    expect(page.title).to eq "Ubicloud Admin - SshPublicKey #{key.ubid}"
  end

  it "paginates past the first page when browsing a table ordered by a non-unique column" do
    Array.new(28 - Strand.count) { Strand.create(prog: "Test", label: "test") }
    expected_second_page = Strand.count - 25

    page.refresh
    click_link "Strand"
    first_page = page.all("#autoforme_table a").map { it["href"] }
    expect(first_page.length).to eq 25

    click_link "Next"
    second_page = page.all("#autoforme_table a").map { it["href"] }
    expect(second_page.length).to eq expected_second_page
    expect(second_page & first_page).to be_empty
  end

  it "ignores bogus ubids when paginating" do
    project_id = Project.create(name: "test").id
    key = SshPublicKey.create(name: "key", public_key: "k v", project_id:)
    page.refresh
    click_link "SshPublicKey"
    page.visit "#{page.current_path}?after=foo"
    click_link key.name
    expect(page.title).to eq "Ubicloud Admin - SshPublicKey #{key.ubid}"
  end

  it "shows semaphores set on the object, if any" do
    fill_in "UBID, UUID, or prefix:term", with: vm_pool.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmPool #{vm_pool.ubid}"
    expect(page).to have_no_content "Semaphores Set:"

    vm_pool.incr_destroy
    page.refresh
    expect(page).to have_content "Semaphores Set: destroy"
  end

  it "shows object's strand, if any" do
    fill_in "UBID, UUID, or prefix:term", with: vm_pool.ubid
    click_button "Show Object"
    path = page.current_path
    expect(page.title).to eq "Ubicloud Admin - VmPool #{vm_pool.ubid}"
    expect(page).to have_content "Strand: Vm::VmPool#create_new_vm | schedule: 2"
    expect(page).to have_no_content "| try"

    vm_pool.strand.update(try: 3)
    visit path
    expect(page).to have_content "| try: 3"

    click_link "Strand"
    expect(page.title).to eq "Ubicloud Admin - Strand #{vm_pool.ubid}"

    vm_pool.strand.destroy
    visit path
    expect(page).to have_no_content "Strand"
  end

  it "shows stripe data for billing info as extra" do
    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    customers_service = instance_double(Stripe::CustomerService)
    allow(StripeClient).to receive(:customers).and_return(customers_service)
    billing_info = BillingInfo.create(stripe_id: "cus_test123")
    expect(customers_service).to receive(:retrieve).with("cus_test123").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
    visit "/model/BillingInfo/#{billing_info.ubid}"
    expect(page.title).to eq "Ubicloud Admin - BillingInfo #{billing_info.ubid}"
    expect(page).to have_content "Stripe Data"
  end

  it "allows browsing and searching BillingInfo" do
    project = Project.create(name: "BillingTest")
    billing_info = BillingInfo.create(stripe_id: "cus_billing123")
    project.update(billing_info_id: billing_info.id)

    click_link "BillingInfo"
    click_link "Search"
    expect(page.title).to eq "Ubicloud Admin - BillingInfo - Search"

    fill_in "Project", with: project.ubid
    fill_in "Stripe", with: "cus_billing123"
    fill_in "Created at", with: billing_info.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [billing_info.ubid, "cus_billing123", "BillingTest", "", billing_info.created_at.to_s]

    click_link billing_info.ubid
    expect(page.title).to eq "Ubicloud Admin - BillingInfo #{billing_info.ubid}"
  end

  it "supports validating VAT for BillingInfo" do
    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    customers_service = instance_double(Stripe::CustomerService)
    allow(StripeClient).to receive(:customers).and_return(customers_service)
    stripe_customer = {"name" => "ACME Inc.", "metadata" => {"tax_id" => "NL123456789B01"}, "address" => {"line1" => "Main Street 1", "country" => "NL"}}
    allow(customers_service).to receive(:retrieve).with("cus_vat123").and_return(stripe_customer)
    billing_info = BillingInfo.create(stripe_id: "cus_vat123")
    path = "/model/BillingInfo/#{billing_info.ubid}/validate-vat"

    visit "/model/BillingInfo/#{billing_info.ubid}"
    click_link "Validate VAT"
    expect(page).to have_current_path path, ignore_query: true
    expect { click_button "Validate VAT" }.to change { Strand.where(prog: "ValidateVat").count }.from(0).to(1)
    expect(page).to have_flash_notice("ValidateVat prog created")
    expect(page.title).to eq "Ubicloud Admin - BillingInfo #{billing_info.ubid}"
    strand = Strand.first(prog: "ValidateVat")
    expect(strand.label).to eq "start"
    expect(strand.stack.first["subject_id"]).to eq billing_info.id
  end

  it "shows stripe data for payment method as extra" do
    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    payment_methods_service = instance_double(Stripe::PaymentMethodService)
    allow(StripeClient).to receive(:payment_methods).and_return(payment_methods_service)
    billing_info = BillingInfo.create(stripe_id: "cus_test123")
    payment_method = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1234567890")
    expect(payment_methods_service).to receive(:retrieve).with("pm_1234567890").and_return(Stripe::StripeObject.construct_from(id: "pm_1234567890", card: {brand: "Visa", last4: "1234", exp_month: 12, exp_year: 2023, country: "NL", funding: "debit", wallet: {type: "apple_pay"}, checks: {address_line1_check: "pass", cvc_check: "pass"}}))
    visit "/model/PaymentMethod/#{payment_method.ubid}"
    expect(page.title).to eq "Ubicloud Admin - PaymentMethod #{payment_method.ubid}"
    expect(page).to have_content "Stripe Data"
  end

  it "allows browsing and searching PaymentMethod" do
    billing_info = BillingInfo.create(stripe_id: "cus_payment123")
    payment_method = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_test456", fraud: true)

    click_link "PaymentMethod"
    click_link "Search"
    expect(page.title).to eq "Ubicloud Admin - PaymentMethod - Search"

    fill_in "Stripe", with: "pm_test456"
    select "True", from: "Fraud"
    fill_in "Created at", with: payment_method.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [payment_method.ubid, "pm_test456", billing_info.ubid, "true", payment_method.created_at.to_s]

    click_link payment_method.ubid
    expect(page.title).to eq "Ubicloud Admin - PaymentMethod #{payment_method.ubid}"
  end

  it "allows browsing and searching PostgresResource" do
    project = Project.create(name: "PgTest")
    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "test-pg",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    ).subject

    click_link "PostgresResource"
    expect(page.title).to eq "Ubicloud Admin - PostgresResource - Browse"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "test-pg", "PgTest", "hetzner-fsn1", "standard-2", "64", "none", "18", "", pg.created_at.to_s,
    ]

    click_link pg.name
    expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg.ubid}"

    click_link "Ubicloud Admin"
    click_link "PostgresResource"
    click_link "Search"
    fill_in "Project", with: project.ubid
    fill_in "Created at", with: pg.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "test-pg", "PgTest", "hetzner-fsn1", "standard-2", "64", "none", "18", "", pg.created_at.to_s,
    ]

    child_pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "test-child-pg",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
      parent_id: pg.id,
    ).subject

    click_link "Search"
    fill_in "Parent", with: pg.ubid
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "test-child-pg", "PgTest", "hetzner-fsn1", "standard-2", "64", "none", "18", "test-pg", child_pg.created_at.to_s,
    ]
  end

  it "allows browsing and searching PostgresServer" do
    project = Project.create(name: "PgTest")
    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "test-pg",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    ).subject
    server = pg.servers.first

    click_link "PostgresServer"
    expect(page.title).to eq "Ubicloud Admin - PostgresServer - Browse"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      server.ubid, server.vm.ubid, "test-pg", "push", "ready", "18", "true", server.created_at.to_s,
    ]

    click_link server.ubid, match: :first
    expect(page.title).to eq "Ubicloud Admin - PostgresServer #{server.ubid}"

    click_link "Ubicloud Admin"
    click_link "PostgresServer"
    click_link "Search"
    fill_in "resource", with: pg.ubid
    fill_in "Created at", with: server.created_at.strftime("%Y-%m")
    select "push", from: "Timeline access"
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      server.ubid, server.vm.ubid, "test-pg", "push", "ready", "18", "true", server.created_at.to_s,
    ]

    click_link "test-pg"
    expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg.ubid}"
  end

  it "renders PostgresServer detail page when resource is nil" do
    project = Project.create(name: "PgTest")
    expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)

    resource_id = PostgresResource.generate_uuid
    server = PostgresServer.create(resource_id:, timeline: create_postgres_timeline(location_id: Location::HETZNER_FSN1_ID), version: PostgresResource.default_version)

    visit "/model/PostgresServer/#{server.ubid}"
    expect(page.title).to eq "Ubicloud Admin - PostgresServer #{server.ubid}"
  end

  it "supports downloading invoice PDF" do
    invoice = Invoice.create(
      project: Project.create(name: "stuff"),
      invoice_number: "invoice-number-378",
      content: {foo: "bar", billing_info: {country: "NL"}},
      begin_time: "2024-11-01 00:00:00",
      end_time: "2024-12-01 00:00:00",
    )

    visit "/model/Invoice/#{invoice.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Invoice #{invoice.ubid}"
    expect(page).to have_link "Download PDF"

    # Redirects to presigned URL when download link is available
    presigner = instance_double(Aws::S3::Presigner)
    expect(Invoice).to receive(:blob_storage_client).and_return(instance_double(Aws::S3::Client))
    expect(Aws::S3::Presigner).to receive(:new).and_return(presigner)
    expect(presigner).to receive(:presigned_url).and_return("https://ubicloud.com/download/invoice/link.pdf")
    page.driver.get "/model/Invoice/#{invoice.ubid}/download_pdf"
    expect(page.driver.response.status).to eq 302
    expect(page.driver.response.headers["Location"]).to eq "https://ubicloud.com/download/invoice/link.pdf"

    # Raises error when download link generation fails
    expect(Invoice).to receive(:blob_storage_client).and_raise("Simulated failure")
    expect { visit "/model/Invoice/#{invoice.ubid}/download_pdf" }.to raise_error(CloverError, "Action link is not available")
  end

  it "supports regenerating invoice PDF" do
    invoice = Invoice.create(
      project: Project.create(name: "stuff"),
      invoice_number: "2411-regenerate-01",
      content: {cost: 10, subtotal: 10, credit: 0, discount: 0, resources: [], billing_info: {name: "ACME", email: "billing@example.com", country: "NL"}},
      begin_time: "2024-11-01 00:00:00",
      end_time: "2024-12-01 00:00:00",
    )
    client = instance_double(Aws::S3::Client)
    expect(Invoice).to receive(:blob_storage_client).and_return(client).twice
    expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: invoice.blob_key).ordered
    expect(client).to receive(:put_object).with(hash_including(key: invoice.blob_key, content_type: "application/pdf")).ordered

    visit "/model/Invoice/#{invoice.ubid}"
    click_link "Regenerate PDF"
    click_button "Regenerate PDF"
    expect(page).to have_flash_notice("Invoice PDF regenerated")
    expect(page.title).to eq "Ubicloud Admin - Invoice #{invoice.ubid}"
  end

  it "supports charging an unpaid invoice" do
    billing_info = BillingInfo.create(stripe_id: "cus_123")
    PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1")
    invoice = Invoice.create(
      project: Project.create(name: "stuff"),
      invoice_number: "2411-charge-01",
      content: {cost: 10, subtotal: 10, credit: 0, discount: 0, resources: [], billing_info: {id: billing_info.id, name: "ACME", email: "billing@example.com", country: "NL"}},
      begin_time: "2024-11-01 00:00:00",
      end_time: "2024-12-01 00:00:00",
    )
    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    payment_intents_service = instance_double(Stripe::PaymentIntentService)
    expect(StripeClient).to receive(:payment_intents).and_return(payment_intents_service).at_least(:once)

    visit "/model/Invoice/#{invoice.ubid}"
    expect(payment_intents_service).to receive(:create).and_raise(Stripe::CardError.new("Your card was declined.", {}))
    click_link "Charge"
    path = page.current_path
    click_button "Charge"
    expect(page).to have_flash_error("Invoice couldn't be charged")
    expect(page.title).to eq "Ubicloud Admin - Invoice #{invoice.ubid}"
    expect(invoice.reload.status).to eq "unpaid"

    expect(payment_intents_service).to receive(:create).and_return(Stripe::PaymentIntent.construct_from(id: "pi_123", status: "succeeded", created: Time.now.to_i))
    client = instance_double(Aws::S3::Client)
    expect(Invoice).to receive(:blob_storage_client).and_return(client)
    expect(client).to receive(:put_object).with(hash_including(key: invoice.blob_key))
    click_link "Charge"
    click_button "Charge"
    expect(page).to have_flash_notice("Invoice charged")
    expect(invoice.reload.status).to eq "paid"

    # Action is unavailable once the invoice is no longer unpaid
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")
  end

  it "supports reissuing an invoice under VAT reverse charge" do
    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 3)).at_least(:once)
    customers_service = instance_double(Stripe::CustomerService)
    expect(StripeClient).to receive(:customers).and_return(customers_service).at_least(:once)
    expect(customers_service).to receive(:retrieve).with("cus_123").and_return({"name" => "ACME", "email" => "billing@example.com", "metadata" => {"tax_id" => "ES44914581C"}, "address" => {"line1" => "Calle Mayor 1", "country" => "ES"}}).at_least(:once)
    billing_info = BillingInfo.create(stripe_id: "cus_123")
    invoice = Invoice.create(
      project: Project.create(name: "stuff", billing_info_id: billing_info.id),
      invoice_number: "2611-reissue-01",
      content: {cost: 33.118, subtotal: 27.37, credit: 0, discount: 0, resources: [], billing_info: {id: billing_info.id, name: "ACME", email: "billing@example.com", country: "ES"}, issuer_info: {name: "Ubicloud B.V."}, vat_info: {rate: 21, reversed: false, amount: 5.748}, payment_intent: "pi_123"},
      begin_time: Time.utc(2026, 11),
      end_time: Time.utc(2026, 12),
      created_at: Time.utc(2026, 12),
      status: "paid",
    )
    preview_rows = -> { page.all(".invoice-reissue-table tbody tr").map { |tr| tr.all("td").map(&:text) } }

    visit "/model/Invoice/#{invoice.ubid}"
    click_link "Reissue"
    path = page.current_path
    expect(page).to have_content "Tax ID ES44914581C is not validated for reverse charge (valid_vat: nil)"

    billing_info.update(valid_vat: true)
    visit path
    billing_info_id = "#{billing_info.id} [#{billing_info.ubid}]"
    expect(preview_rows.call).to eq [
      ["name", "ACME", "ACME"],
      ["email", "billing@example.com", "billing@example.com"],
      ["address", "", "Calle Mayor 1"],
      ["country", "ES", "ES"],
      ["city", "", ""],
      ["state", "", ""],
      ["postal_code", "", ""],
      ["tax_id", "", "ES44914581C"],
      ["company_name", "", ""],
      ["note", "", ""],
      ["id", billing_info_id, billing_info_id],
      ["ubid", "", billing_info.ubid],
      ["in_eu_vat", "", "true"],
      ["Issuer", "Ubicloud B.V.", "Ubicloud B.V."],
      ["vat_info", "{\"rate\":21,\"amount\":5.748,\"reversed\":false}", "{\"rate\":0,\"reversed\":true}"],
      ["Total", "$33.12", "$27.37"],
      ["Refund", "", "5.75 USD"],
    ]

    refunds_service = instance_double(Stripe::RefundService)
    expect(StripeClient).to receive(:refunds).and_return(refunds_service).twice
    expect(refunds_service).to receive(:create).with({payment_intent: "pi_123", amount: 575}, {idempotency_key: "invoice-#{invoice.ubid}-reissue-refund"}).and_raise(Stripe::InvalidRequestError.new("Charge ch_123 has already been refunded.", "amount"))
    click_button "Reissue"
    expect(page).to have_flash_error("Charge ch_123 has already been refunded.")
    expect(page.title).to eq "Ubicloud Admin - Invoice #{invoice.ubid}"

    expect(refunds_service).to receive(:create).with({payment_intent: "pi_123", amount: 575}, {idempotency_key: "invoice-#{invoice.ubid}-reissue-refund"}).and_return(Stripe::Refund.construct_from(id: "re_123"))
    client = instance_double(Aws::S3::Client)
    expect(Invoice).to receive(:blob_storage_client).and_return(client).exactly(4).times
    expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: "2026/11/eu/Ubicloud-2026-11-2611-reissue-01.pdf")
    expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: "2026/11/eu_vat_reversed/Ubicloud-2026-11-2611-reissue-01.pdf")
    expect(client).to receive(:put_object).with(bucket: Config.invoices_bucket_name, key: "2026/11/eu_vat_reversed/Ubicloud-2026-11-2611-reissue-01.pdf", body: instance_of(String), content_type: "application/pdf", if_none_match: "*").twice
    expect(Clog).to receive(:emit).with("Invoice reissued", {invoice_reissued: {ubid: invoice.ubid, refund: {"id" => "re_123", "amount_cents" => 575, "created_at" => Time.utc(2026, 12, 3)}, admin: "admin"}}).and_call_original
    click_link "Reissue"
    click_button "Reissue"
    expect(page).to have_flash_notice("Invoice reissued and 5.75 USD refunded")
    expect(invoice.reload.content["vat_info"]).to eq({"rate" => 0, "reversed" => true})

    expect(Clog).to receive(:emit).with("Invoice reissued", {invoice_reissued: {ubid: invoice.ubid, refund: nil, admin: "admin"}}).and_call_original
    click_link "Reissue"
    expect(preview_rows.call.last).to eq ["Refund", "", "0.00 USD"]
    click_button "Reissue"
    expect(page).to have_flash_notice("Invoice reissued")

    invoice.update(status: "waiting_transfer")
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")
  end

  it "supports updating invoice status" do
    invoice = Invoice.create(
      project: Project.create(name: "stuff"),
      invoice_number: "2411-status-01",
      content: {cost: 10},
      begin_time: "2024-11-01 00:00:00",
      end_time: "2024-12-01 00:00:00",
    )

    visit "/model/Invoice/#{invoice.ubid}"
    click_link "Update Status"
    expect(page).to have_select("status", selected: "unpaid")
    select "doubtful", from: "status"
    click_button "Update Status"
    expect(page).to have_flash_notice("Invoice status updated")
    expect(invoice.reload.status).to eq "doubtful"
  end

  it "shows quotas for project as extra" do
    project = Project.create(name: "test")
    project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpu"]["id"], value: 400)
    create_vm(project_id: project.id, vcpus: 16)

    visit "/model/Project/#{project.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"
    find("summary", text: "Quotas").click
    expect(page.all(".project-quota-table tbody tr").map { it.all("td").map(&:text) }).to eq [
      ["VmVCpu", "32", "16"],
      ["GithubRunnerVCpu", "400", "0"],
      ["GithubRunnerVCpuArm", "100", "0"],
      ["GithubRunnerVCpuAws", "128", "0"],
      ["GithubRunnerVCpuArmAws", "128", "0"],
      ["PostgresVCpu", "128", "0"],
      ["KubernetesVCpu", "32", "0"],
      ["MachineImageVersion", "16", "0"],
    ]
  end

  it "shows current usage for project as extra" do
    now = Time.now.utc.round
    expect(Time).to receive(:now).and_return([now, Time.utc(now.year, now.month) + 3600].max).at_least(:once)

    project = Project.create(name: "test")
    vm = create_vm(project_id: project.id)
    BillingRecord.create(
      project_id: project.id,
      resource_id: vm.id,
      resource_name: vm.name,
      span: Sequel::Postgres::PGRange.new(Time.now - 3600, nil),
      billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"],
      amount: vm.vcpus,
    )

    visit "/model/Project/#{project.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Project #{project.ubid}"
    find("summary", text: /Current Usage \(subtotal: \$[\d.]+, cost: \$[\d.]+\)/).click
    expect(page.all(".project-usage-table tbody tr").count).to eq 1
    expect(page.all(".project-usage-table tbody tr").first.all("td").map(&:text)).to eq ["test-vm", "VmVCpu", "standard", "60 minutes", "$0.046"]
  end

  it "shows hosted resources and utilized VM hosts for a Project as extra" do
    project = Project.create(name: "some-customer")
    other_project = Project.create(name: "some-other-customer")
    service_project = Project.create(name: "internal-service")
    vm_host = create_vm_host
    other_vm_host = create_vm_host(location_id: Location::HETZNER_HEL1_ID, allocation_state: "draining")

    # A VM owned by another project on the same host must never appear here.
    create_vm(vm_host_id: vm_host.id, project_id: other_project.id, name: "other-project-vm")

    reload = -> {
      visit "/model/Project/#{project.ubid}"
      page.all("summary").each(&:click)
    }
    hosts_rows = -> { page.all(".project-vm-hosts-table tbody tr").map { it.all("td").map(&:text) } }
    resource_rows = -> { page.all(".project-resources-table tbody tr").map { it.all("td").map(&:text).first(4) }.sort_by { it[2] } }

    # Before any resource is hosted for this project: no resource/host tables.
    reload.call
    expect(page).to have_no_css(".project-resources-table")
    expect(page).to have_no_css(".project-vm-hosts-table")

    # Plain customer VM, owned directly by the project.
    create_vm(vm_host_id: vm_host.id, project_id: project.id, name: "customer-vm")
    reload.call
    expect(page.all(".project-resources-table thead th").map(&:text)).to eq(["Type", "Resource", "VM", "VM Host", "vCPUs", "Created At"])
    expect(page.all(".project-vm-hosts-table thead th").map(&:text)).to eq(["VM Host", "Location", "State", "VMs", "PostgreSQL", "Kubernetes", "GitHub Runners", "Total"])
    expect(resource_rows.call).to eq([["VM", "", "customer-vm", vm_host.ubid]])
    expect(hosts_rows.call).to eq([[vm_host.ubid, "hetzner-fsn1", "accepting", "1", "0", "0", "0", "1"]])

    pg = create_postgres_resource(project:, location_id: vm_host.location_id)
    pg_vm = create_postgres_server(resource: pg).vm
    pg_vm.update(vm_host_id: vm_host.id, project_id: service_project.id)
    reload.call
    expect(resource_rows.call).to eq([
      ["VM", "", "customer-vm", vm_host.ubid],
      ["PostgreSQL", pg.name, pg_vm.name, vm_host.ubid],
    ].sort_by { it[2] })
    expect(hosts_rows.call).to eq([[vm_host.ubid, "hetzner-fsn1", "accepting", "1", "1", "0", "0", "2"]])

    k8s_ps = PrivateSubnet.create(name: "k8s-ps", project_id: project.id, location_id: vm_host.location_id, net4: "10.1.0.0/26", net6: "fdfb::/64")
    cluster = KubernetesCluster.create(project_id: project.id, name: "k8s-cluster", private_subnet_id: k8s_ps.id, location_id: vm_host.location_id, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first, target_node_size: "standard-2")
    KubernetesNode.create(kubernetes_cluster_id: cluster.id, vm_id: create_vm(vm_host_id: vm_host.id, project_id: service_project.id, name: "k8s-vm").id)
    reload.call
    expect(resource_rows.call).to eq([
      ["VM", "", "customer-vm", vm_host.ubid],
      ["PostgreSQL", pg.name, pg_vm.name, vm_host.ubid],
      ["Kubernetes", "k8s-cluster", "k8s-vm", vm_host.ubid],
    ].sort_by { it[2] })
    expect(hosts_rows.call).to eq([[vm_host.ubid, "hetzner-fsn1", "accepting", "1", "1", "1", "0", "3"]])

    # The GitHub runner runs on the other host, so a second host row appears.
    installation = GithubInstallation.create(installation_id: 99, name: "gh-org", type: "Organization", project_id: project.id)
    gh_vm = create_vm(vm_host_id: other_vm_host.id, project_id: service_project.id, name: "gh-runner-vm")
    GithubRunner.create(vm_id: gh_vm.id, location_id: gh_vm.location_id, repository_name: "repo", label: "ubicloud", installation_id: installation.id)
    reload.call
    expect(resource_rows.call).to eq([
      ["VM", "", "customer-vm", vm_host.ubid],
      ["PostgreSQL", pg.name, pg_vm.name, vm_host.ubid],
      ["Kubernetes", "k8s-cluster", "k8s-vm", vm_host.ubid],
      ["GitHub Runner", "gh-org", "gh-runner-vm", other_vm_host.ubid],
    ].sort_by { it[2] })
    expect(hosts_rows.call).to eq([
      [vm_host.ubid, "hetzner-fsn1", "accepting", "1", "1", "1", "0", "3"],
      [other_vm_host.ubid, "hetzner-hel1", "draining", "0", "0", "0", "1", "1"],
    ].sort_by(&:first))

    expect(page).to have_no_content("other-project-vm")
  end

  it "converts ubids to link" do
    p = Page.create(summary: "test", tag: "a", details: {"related_resources" => [vm_pool.ubid, "cc489f465gqa5pzq04gch3162h"]})
    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"

    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"

    click_link vm_pool.ubid
    expect(page.title).to eq "Ubicloud Admin - VmPool #{vm_pool.ubid}"
  end

  it "shows sshable information for object, if any" do
    vm_host = Prog::Vm::HostNexus.assemble("1.2.3.4").subject
    fill_in "UBID, UUID, or prefix:term", with: vm_host.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vm_host.ubid}"
    expect(page).to have_content "SSH Command: ssh root@1.2.3.4"

    project = Project.create(name: "Default")
    vm = Prog::Vm::Nexus.assemble_with_sshable(project.id, sshable_unix_user: "ubi", name: "sshable-vm").subject
    vm.sshable.update(host: "5.6.7.8")
    visit "/"
    fill_in "UBID, UUID, or prefix:term", with: vm.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    expect(page).to have_content "SSH Command: ssh ubi@5.6.7.8"

    visit "/"
    fill_in "UBID, UUID, or prefix:term", with: vm_pool.ubid
    click_button "Show Object"
    expect(page).to have_no_content "SSH Command"
  end

  it "shows active pages on index page, grouped by related host" do
    expect(page).to have_no_content "Active Pages"

    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    page.refresh
    expect(page).to have_content "1 Active Pages"
    expect(page_data).to eq [
      ["", "some problem", "[]", "{}"],
    ]
    click_link page1.summary
    expect(page.title).to eq "Ubicloud Admin - Page #{page1.ubid}"

    Prog::PageNexus.assemble("another problem", %w[b].freeze, vm_pool.ubid, resource_id: nil).subject
    visit "/"
    expect(page).to have_content "2 Active Pages"
    expect(page_data).to eq [
      ["", "some problem", "[]", "{}"],
      ["another problem", "[\"#{vm_pool.ubid}\"]", "{}"],
    ]
    click_link vm_pool.ubid
    expect(page.title).to eq "Ubicloud Admin - VmPool #{vm_pool.ubid}"

    vmh = Prog::Vm::HostNexus.assemble("1.2.3.4").subject
    pj = Project.create(name: "test")
    vm = Prog::Vm::Nexus.assemble("a a", pj.id).subject
    vm.update(vm_host_id: vmh.id)
    Prog::PageNexus.assemble("third problem", %w[c].freeze, vm.ubid, resource_id: nil).subject
    visit "/"
    expect(page).to have_content "3 Active Pages"
    expect(page_data).to eq [
      [vmh.ubid, "third problem", "[\"#{vm.ubid}\"]", "{}"],
      ["", "some problem", "[]", "{}"],
      ["another problem", "[\"#{vm_pool.ubid}\"]", "{}"],
    ]

    click_link vmh.ubid
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    visit "/"
    click_link vm.ubid
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
  end

  it "omits the backtrace from the details of active pages on index page" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil, extra_data: {"exception" => {"class" => "RuntimeError", "backtrace" => ["clover.rb:1"]}, "causes" => [{"class" => "KeyError", "backtrace" => ["clover.rb:2"]}]}).subject
    visit "/"
    expect(page_data).to eq [
      ["", "some problem", "[]", "{\"causes\" => [{\"class\" => \"KeyError\"}], \"exception\" => {\"class\" => \"RuntimeError\"}}"],
    ]
    expect(page).to have_no_content "clover.rb:"

    click_link page1.summary
    expect(page).to have_content "clover.rb:1"
    expect(page).to have_content "clover.rb:2"
  end

  it "omits the probed links from the details of active pages on index page" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil, extra_data: {"hosts" => [{"loss_percent" => 0.2, "probed_links" => ["0.2% to a peer"]}]}).subject
    visit "/"
    expect(page_data).to eq [
      ["", "some problem", "[]", "{\"hosts\" => [{\"loss_percent\" => 0.2}]}"],
    ]
    expect(page).to have_no_content "0.2% to a peer"

    click_link page1.summary
    expect(page).to have_content "0.2% to a peer"
  end

  it "hides snoozed pages on index page and shows a note about them" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    page2 = Prog::PageNexus.assemble("another problem", %w[b].freeze, nil, resource_id: nil).subject
    visit "/"
    expect(page).to have_content "2 Active Pages"
    expect(page).to have_no_content "snoozed page"

    PageSnooze.create(page_id: page1.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "waiting")
    visit "/"
    expect(page).to have_content "1 Active Pages"
    expect(page).to have_no_content "some problem"
    expect(page).to have_content "See 1 more snoozed page"

    PageSnooze.create(page_id: page2.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "waiting")
    visit "/"
    expect(page).to have_no_content "Active Pages"
    expect(page).to have_content "See 2 more snoozed pages"

    PageSnooze.where(page_id: page1.id).update(snooze_until: Time.now - 60)
    visit "/"
    expect(page).to have_content "1 Active Pages"
    expect(page).to have_content "some problem"
    expect(page).to have_content "See 1 more snoozed page"
  end

  it "lists snoozed pages, reporting the snooze that keeps each hidden" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    page2 = Prog::PageNexus.assemble("another problem", %w[b].freeze, nil, resource_id: nil).subject
    visit "/snoozed-pages"
    expect(page.title).to eq "Ubicloud Admin - Snoozed Pages"
    expect(page).to have_content "No data available for Snoozed Pages table"

    long_snooze = PageSnooze.create(page_id: page1.id, snooze_until: Time.now + 7200, snoozed_by: "admin", note: "waiting on Hadi")
    PageSnooze.create(page_id: page1.id, snooze_until: Time.now + 1800, snoozed_by: "someone", note: "shorter, later snooze")
    short_snooze = PageSnooze.create(page_id: page2.id, snooze_until: Time.now + 900, snoozed_by: "admin", note: "replication lag")

    visit "/"
    click_link "See 2 more snoozed pages"
    expect(page.title).to eq "Ubicloud Admin - Snoozed Pages"
    expect(page.all(".snoozed-page-table tbody tr").map { it.all("td").map(&:text) }).to eq [
      ["another problem", page2.created_at.strftime("%F %T"), short_snooze.snooze_until.strftime("%F %T"), "admin", "replication lag", ""],
      ["some problem", page1.created_at.strftime("%F %T"), long_snooze.snooze_until.strftime("%F %T"), "admin", "waiting on Hadi", ""],
    ]

    click_link "some problem"
    expect(page.title).to eq "Ubicloud Admin - Page #{page1.ubid}"
  end

  it "unsnoozes a page, ending every snooze still hiding it" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    # The created_at default is the transaction timestamp. All rows in one
    # spec get the same value. Set created_at to put these two rows in order.
    PageSnooze.create(page_id: page1.id, created_at: Time.now - 3600, snooze_until: Time.now + 7200, snoozed_by: "admin", note: "waiting on Hadi")
    PageSnooze.create(page_id: page1.id, snooze_until: Time.now + 1800, snoozed_by: "someone", note: "overlapping snooze")

    visit "/snoozed-pages"
    within(".snoozed-page-table") { click_button "Unsnooze" }
    expect(page).to have_flash_notice("Page unsnoozed")
    # The action returns to the Page. The Page keeps the snooze rows.
    expect(page.title).to eq "Ubicloud Admin - Page #{page1.ubid}"
    notes = page.all(".page-snooze-table td:last-child").map(&:text)
    expect(notes).to eq ["overlapping snooze", "waiting on Hadi"]

    visit "/snoozed-pages"
    expect(page).to have_content "No data available for Snoozed Pages table"

    visit "/"
    expect(page).to have_content "1 Active Pages"
    expect(page).to have_content "some problem"
    expect(page).to have_no_content "snoozed page"
  end

  it "unsnoozes a page from its own detail page" do
    page1 = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    PageSnooze.create(page_id: page1.id, snooze_until: Time.now + 7200, snoozed_by: "admin", note: "waiting")

    visit "/model/Page/#{page1.ubid}"
    within("#action-list") { click_button "Unsnooze" }
    expect(page).to have_flash_notice("Page unsnoozed")

    visit "/"
    expect(page).to have_content "some problem"
    expect(page).to have_no_content "snoozed page"
  end

  it "counts snoozed info pages separately from the other snoozed pages" do
    info_page = Prog::PageNexus.assemble("info problem", %w[c].freeze, nil, resource_id: nil, severity: "info").subject
    other_info_page = Prog::PageNexus.assemble("another notice", %w[d].freeze, nil, resource_id: nil, severity: "info").subject
    error_page = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil).subject
    visit "/"
    expect(page).to have_css("h2", text: "Info Pages")
    expect(page).to have_content "info problem"
    expect(page).to have_no_content "snoozed"

    PageSnooze.create(page_id: info_page.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "low priority")
    PageSnooze.create(page_id: error_page.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "waiting")
    visit "/"
    expect(page).to have_no_content "info problem"
    expect(page.find_by_id("snoozed-pages-note").text).to eq "See 1 more snoozed page"
    expect(page.find_by_id("snoozed-info-pages-note").text).to eq "See 1 more snoozed info page"
    expect(page).to have_content "another notice"

    # The section stays when all info pages are snoozed. Only the note shows.
    PageSnooze.create(page_id: other_info_page.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "low priority")
    visit "/"
    expect(page).to have_css("h2", text: "Info Pages")
    expect(page).to have_no_css(".info-page-table")
    expect(page.find_by_id("snoozed-info-pages-note").text).to eq "See 2 more snoozed info pages"
  end

  it "handles request for invalid ubid" do
    fill_in "UBID, UUID, or prefix:term", with: "foo"
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Search"
    expect(page).to have_content("Use prefix:term syntax to search")

    visit "/"
    fill_in "UBID, UUID, or prefix:term", with: "ts1cyaqvp5ha6j5jt8ypbyagw9"
    expect { click_button "Show Object" }.to raise_error(RuntimeError, "admin route not handled: /model/SubjectTag/ts1cyaqvp5ha6j5jt8ypbyagw9")
  end

  it "handles request for invalid model or missing object" do
    %w[/model/Foo/ts1cyaqvp5ha6j5jt8ypbyagw9
      /model/DeletedRecord/ts1cyaqvp5ha6j5jt8ypbyagw9
      /model/SubjectTag/ts1cyaqvp5ha6j5jt8ypbyagw9].freeze.each do |path|
      expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")
    end
  end

  it "raises for 404 by default in tests" do
    expect { visit "/invalid-page" }.to raise_error(RuntimeError)
  end

  it "shows 404 page if DONT_RAISE_ADMIN_ERRORS environment variable is set" do
    dont_raise_admin_errors do
      visit "/invalid-page"
      expect(page.title).to eq "Ubicloud Admin - File Not Found"
    end
  end

  it "links to archived-record-by-id on 404 when path contains ubid" do
    dont_raise_admin_errors do
      vm = create_vm(name: "life-after-death")
      visit "/model/Vm/#{vm.ubid}"
      expect(page).to have_content("life-after-death")
      vm.destroy
      visit "/model/Vm/#{vm.ubid}"
      click_link "searching archived records"
      expect(page).to have_content("life-after-death")
    end
  end

  it "raises errors by default in tests" do
    expect { visit "/error" }.to raise_error(RuntimeError)
  end

  it "shows error page for errors if DONT_RAISE_ADMIN_ERRORS environment variable is set" do
    dont_raise_admin_errors do
      expect(Clog).to receive(:emit).with("admin route exception", instance_of(Hash)).and_call_original
      visit "/error"
      expect(page.title).to eq "Ubicloud Admin - Internal Server Error"
    end
  end

  it "returns 400 for multipart request bodies" do
    dont_raise_admin_errors do
      expect(Clog).not_to receive(:emit).with("admin route exception", anything)
      page.driver.post "/login", "--x\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nb\r\n--x--\r\n", "CONTENT_TYPE" => "multipart/form-data; boundary=x"
      expect(page.status_code).to eq 400
      expect(page.driver.response.body).to include "<title>Ubicloud Admin - Invalid Request: multipart request body submitted</title>"
    end
  end

  it "handles incorrect/missing CSRF tokens" do
    schedule = Time.now + 10
    st = Strand.create(prog: "Test", label: "hop_entry", schedule:)
    fill_in "UBID, UUID, or prefix:term", with: st.ubid
    click_button "Show Object"

    find("#action-list input[name=_csrf]", visible: :all).set("")
    click_button "Schedule Strand to Run Immediately"
    expect(page.title).to eq "Ubicloud Admin - Invalid Security Token"
    expect(page).to have_flash_error("An invalid security token submitted with this request, please try again")
    expect(st.reload.schedule).not_to be_within(5).of(Time.now)
  end

  it "raises for 404 by default for missing action" do
    location = Location.create(name: "l1", display_name: "l1", ui_name: "l1", visible: true, provider: "aws")
    path = "/model/Location/#{location.ubid}/invalid"
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")
  end

  it "supports scheduling strands to run immediately" do
    schedule = Time.now + 10
    st = Strand.create(prog: "Test", label: "hop_entry", schedule:)
    fill_in "UBID, UUID, or prefix:term", with: st.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"

    click_button "Schedule Strand to Run Immediately"
    expect(page).to have_flash_notice("Scheduled strand to run immediately")
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"
    expect(st.reload.schedule).to be_within(5).of(Time.now)
  end

  it "supports adding 5 minutes to strand schedule" do
    schedule = Time.now + 10
    st = Strand.create(prog: "Test", label: "hop_entry", schedule:)
    fill_in "UBID, UUID, or prefix:term", with: st.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"

    click_link "Extend Schedule"
    fill_in "minutes", with: "5"
    click_button "Extend Schedule"
    expect(page).to have_flash_notice("Extended schedule")
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"
    expect(st.reload.schedule).to be_within(5).of(schedule + 300)
  end

  it "shows empty semaphore list for strand without semaphore_names" do
    st = Strand.create(prog: "Test", label: "test")
    visit "/model/Strand/#{st.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"

    click_link "Increment Semaphore"
    expect(page).to have_select("name", options: [""])
  end

  it "supports incrementing semaphore of strand" do
    vp = VmPool.create(
      size: 3,
      vm_size: "standard-2",
      boot_image: "img",
      location_id: Location::HETZNER_FSN1_ID,
      storage_size_gib: 86,
    )
    st = Strand.create_with_id(vp, prog: "Vm::VmPool", label: "wait")
    visit "/model/Strand/#{st.ubid}"
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"

    click_link "Increment Semaphore"
    select "destroy", from: "name"
    select "destroying", from: "name_confirmation"
    expect { click_button "Increment Semaphore" }.to raise_error(CloverError)
    expect(st.reload.semaphores.map(&:name)).not_to include("destroy")

    visit "/model/Strand/#{st.ubid}/incr_semaphore"
    select "destroy", from: "name"
    select "destroy", from: "name_confirmation"
    click_button "Increment Semaphore"
    expect(page).to have_flash_notice("Incremented semaphore")
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"
    expect(st.reload.semaphores.map(&:name)).to include("destroy")

    Semaphore.incr(st.id, "destroying")

    visit "/model/Strand/#{st.ubid}/decr_semaphore"
    select "destroy", from: "name"
    select "destroying", from: "name_confirmation"
    expect { click_button "Decrement Semaphore" }.to raise_error(CloverError)
    expect(st.reload.semaphores.map(&:name)).to include("destroy")

    visit "/model/Strand/#{st.ubid}/decr_semaphore"
    select "destroy", from: "name"
    select "destroy", from: "name_confirmation"
    click_button "Decrement Semaphore"
    expect(page).to have_flash_notice("Decremented semaphore")
    expect(page.title).to eq "Ubicloud Admin - Strand #{st.ubid}"
    expect(st.reload.semaphores.map(&:name)).not_to include("destroy")
  end

  it "allows browsing and searching BootImage" do
    vm_host = create_vm_host
    boot_image = BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14)

    click_link "BootImage"
    expect(page.title).to eq "Ubicloud Admin - BootImage - Browse"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "ubuntu-jammy", "20220202", vm_host.ubid, "14", "", boot_image.created_at.to_s,
    ]

    click_link "ubuntu-jammy"
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"

    click_link "Ubicloud Admin"
    click_link "BootImage"
    click_link "Search"
    fill_in "Vm host", with: vm_host.ubid
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "ubuntu-jammy", "20220202", vm_host.ubid, "14", "", boot_image.created_at.to_s,
    ]

    click_link "Search"
    fill_in "Created at", with: boot_image.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "ubuntu-jammy", "20220202", vm_host.ubid, "14", "", boot_image.created_at.to_s,
    ]

    boot_image.update(activated_at: Time.now)
    click_link "Search"
    fill_in "Activated at", with: boot_image.reload.activated_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq [
      "ubuntu-jammy", "20220202", vm_host.ubid, "14", boot_image.activated_at.to_s, boot_image.created_at.to_s,
    ]
  end

  it "supports removing BootImages" do
    vm_host = create_vm_host
    boot_image = BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14)

    visit "/model/BootImage/#{boot_image.ubid}"
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"

    click_link "Remove Boot Image"
    click_button "Remove Boot Image"
    expect(page).to have_flash_notice("Boot image removal scheduled")
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"
    expect(Strand.where(prog: "RemoveBootImage", label: "start").count).to eq 1
  end

  it "supports activating BootImages" do
    vm_host = create_vm_host
    boot_image = BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14)

    visit "/model/BootImage/#{boot_image.ubid}"
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"

    expect(boot_image.activated_at).to be_nil
    click_link "Activate Boot Image"
    click_button "Activate Boot Image"
    expect(page).to have_flash_notice("Boot image activated")
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"
    expect(boot_image.reload.activated_at).not_to be_nil
  end

  it "supports disabling BootImages" do
    vm_host = create_vm_host
    boot_image = BootImage.create(name: "ubuntu-jammy", version: "20220202", vm_host_id: vm_host.id, size_gib: 14, activated_at: Time.now)

    visit "/model/BootImage/#{boot_image.ubid}"
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"

    expect(boot_image.activated_at).not_to be_nil
    click_link "Disable Boot Image"
    click_button "Disable Boot Image"
    expect(page).to have_flash_notice("Boot image disabled")
    expect(page.title).to eq "Ubicloud Admin - BootImage #{boot_image.ubid}"
    expect(boot_image.reload.activated_at).to be_nil
  end

  it "supports adding DNS records to zones and deleteing DNS records" do
    project = Project.create(name: "dns-test")
    dns_zone = DnsZone.create(name: "test.example.com", project_id: project.id)
    Strand.create_with_id(dns_zone, prog: "DnsZone::DnsZoneNexus", label: "start")

    visit "/model/DnsZone/#{dns_zone.ubid}"
    expect(page.title).to eq "Ubicloud Admin - DnsZone #{dns_zone.ubid}"

    click_link "Add DNS Record"
    fill_in "name (without zone)", with: "t"
    fill_in "type", with: "A"
    fill_in "data", with: "1.2.3.4"
    fill_in "ttl", with: "90"
    click_button "Add DNS Record"
    expect(page.title).to eq "Ubicloud Admin - DnsZone #{dns_zone.ubid}"
    expect(page).to have_flash_notice("Added DNS Record")
    expect(dns_zone.reload.refresh_dns_servers_set?).to be true
    expect(dns_zone.records.length).to eq 1
    record = dns_zone.records.first
    expect(record.name).to eq "t.test.example.com."
    expect(record.type).to eq "A"
    expect(record.data).to eq "1.2.3.4"
    expect(record.ttl).to eq 90
    expect(record.tombstoned).to be false

    Semaphore.where(name: "refresh_dns_servers").delete
    visit "/model/DnsRecord/#{record.ubid}"
    expect(page.title).to eq "Ubicloud Admin - DnsRecord #{record.ubid}"
    click_link "Delete DNS Record"
    click_button "Delete DNS Record"
    expect(page.title).to eq "Ubicloud Admin - DnsRecord #{record.ubid}"
    expect(page).to have_flash_notice("Deleted DNS Record")
    expect(dns_zone.reload.refresh_dns_servers_set?).to be true
    expect(dns_zone.records.length).to eq 2
    record = dns_zone.records.find { it.id != record.id }
    expect(record.name).to eq "t.test.example.com."
    expect(record.type).to eq "A"
    expect(record.data).to eq "1.2.3.4"
    expect(record.ttl).to eq 90
    expect(record.tombstoned).to be true
  end

  it "supports restarting Vms" do
    vm = Prog::Vm::Nexus.assemble("dummy-public key", Project.create(name: "Default").id, name: "dummy-vm-1").subject
    fill_in "UBID, UUID, or prefix:term", with: vm.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"

    expect(vm.semaphores_dataset.select_map(:name)).to eq []
    click_link "Restart"
    click_button "Restart"
    expect(page).to have_flash_notice("Restart scheduled for Vm")
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    expect(vm.semaphores_dataset.select_map(:name)).to eq ["restart"]
  end

  it "supports stopping Vms" do
    vm = Prog::Vm::Nexus.assemble("dummy-public key", Project.create(name: "Default").id, name: "dummy-vm-1").subject
    fill_in "UBID, UUID, or prefix:term", with: vm.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"

    expect(vm.semaphores_dataset.select_map(:name)).to eq []
    click_link "Stop"
    click_button "Stop"
    expect(page).to have_flash_notice("Stop scheduled for Vm")
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    expect(vm.semaphores_dataset.select_order_map(:name)).to eq ["admin_stop", "stop"]
  end

  it "supports preparing metal Vms to move" do
    vm = Prog::Vm::Nexus.assemble("dummy-public key", Project.create(name: "Default").id, name: "dummy-vm-1").subject
    fill_in "UBID, UUID, or prefix:term", with: vm.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"

    expect(vm.semaphores_dataset.select_map(:name)).to eq []
    click_link "Prepare to Move"
    click_button "Prepare to Move"
    expect(page).to have_flash_notice("Prepare to move scheduled for Vm")
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    expect(vm.semaphores_dataset.select_order_map(:name)).to eq ["prepare_to_move", "stop"]
  end

  it "does not support preparing non-metal Vms to move" do
    dont_raise_admin_errors do
      location = Location.create(name: "l1", display_name: "l1", ui_name: "l1", visible: true, provider: "aws")
      vm = create_vm(location_id: location.id)
      visit "/model/Vm/#{vm.ubid}/prepare_to_move"
      click_button "Prepare to Move"
      expect(page).to have_content "InvalidRequest: Prepare to move is only supported for metal Vms"
      expect(vm.semaphores_dataset.select_map(:name)).to eq []
    end
  end

  it "supports moving a Vm ready to move to a host in the same location" do
    vm = create_archive_ready_vm(name: "test-name", public_key: "a a")
    vm.incr_prepare_to_move
    vm.strand.update(label: "stopped_by_admin")
    vm.vm_host.update(total_cpus: 24)
    private_subnet = PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64",
      net4: "1.1.1.0/26", state: "waiting", project_id: vm.project_id)
    Nic.create(private_subnet_id: private_subnet.id, private_ipv6: "fd10:9b0b:6b4b:8fbb:abc::", private_ipv4: "10.0.0.1",
      mac: "00:00:00:00:00:00", encryption_key: "0x736f6d655f656e6372797074696f6e5f6b6579", name: "old-vm-nic",
      vm_id: vm.id, state: "active")
    create_vm_host(location_id: Location::HETZNER_HEL1_ID)
    VhostBlockBackend.create(version: "0.5.1", allocation_weight: 100, vm_host_id: vm.vm_host_id)

    fill_in "UBID, UUID, or prefix:term", with: vm.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"

    click_link "Move to Host"
    expect(page.all("select[name=vm_host_id] option").map(&:text)).to eq ["", vm.vm_host.ubid]
    select vm.vm_host.ubid
    click_button "Move to Host"
    expect(page).to have_flash_notice("Vm move scheduled")
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"

    expect(vm.reload.name).to start_with("moving-with-")
    new_vm = Vm.first(name: "test-name")
    expect(new_vm.id).not_to eq vm.id
    expect(new_vm.strand.stack.first["force_host_id"]).to eq vm.vm_host_id
  end

  it "does not support moving a Vm that is not ready to move" do
    dont_raise_admin_errors do
      vm = create_archive_ready_vm(name: "test-name", public_key: "a a")

      visit "/model/Vm/#{vm.ubid}/move"
      select vm.vm_host.ubid
      click_button "Move to Host"
      expect(page).to have_flash_error("Vm is not ready to move")
      expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
    end
  end

  it "supports restarting PostgresResource" do
    project_id = Project.create(name: "Default").id
    expect(Config).to receive(:postgres_service_project_id).and_return(project_id).at_least(:once)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id:,
      location_id: Location::HETZNER_FSN1_ID,
      name: "a",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    ).subject
    fill_in "UBID, UUID, or prefix:term", with: pg.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg.ubid}"

    expect(Semaphore.where(strand_id: pg.servers_dataset.select_map(:id)).select_order_map(:name)).to eq ["initial_provisioning"]
    click_link "Restart"
    click_button "Restart"
    expect(page).to have_flash_notice("Restart scheduled for PostgresResource")
    expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg.ubid}"
    expect(Semaphore.where(strand_id: pg.servers_dataset.select_map(:id)).select_order_map(:name)).to eq ["initial_provisioning", "restart"]
  end

  it "supports moving VmHost to draining/accepting state" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(vmh.allocation_state).to eq "unprepared"

    click_link "Move to Draining"
    click_button "Move to Draining"
    expect(page).to have_flash_notice("Host allocation state changed to draining")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(vmh.reload.allocation_state).to eq "draining"
    expect(find_by_id("action-list").all("a").map(&:text)).to eq ["Move to Accepting", "Reboot", "Move to Location", "Force Create VM", "Download Boot Image"]

    click_link "Move to Accepting"
    click_button "Move to Accepting"
    expect(page).to have_flash_notice("Host allocation state changed to accepting")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(vmh.reload.allocation_state).to eq "accepting"
    expect(find_by_id("action-list").all("a").map(&:text)).to eq ["Move to Draining", "Reboot", "Move to Location", "Force Create VM", "Download Boot Image"]
  end

  it "does not allow moving a VmHost to the allocation state it already has" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    vmh.update(allocation_state: "draining")
    visit "/model/VmHost/#{vmh.ubid}/accept"
    vmh.update(allocation_state: "accepting")

    dont_raise_admin_errors do
      click_button "Move to Accepting"
      expect(page.title).to eq "Ubicloud Admin - File Not Found"

      visit "/model/VmHost/#{vmh.ubid}/accept"
      expect(page.title).to eq "Ubicloud Admin - File Not Found"
    end
  end

  it "supports rebooting VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    expect(vmh.semaphores_dataset.select_map(:name)).to eq []
    click_link "Reboot"
    click_button "Reboot"
    expect(page).to have_flash_notice("Reboot scheduled for VmHost")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(vmh.semaphores_dataset.select_map(:name)).to eq ["reboot"]
  end

  it "supports hardware reseting VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    expect(vmh.semaphores_dataset.select_map(:name)).to eq []
    click_link "Hardware Reset"
    click_button "Hardware Reset"
    expect(page).to have_flash_notice("Hardware reset scheduled for VmHost")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(vmh.semaphores_dataset.select_map(:name)).to eq ["hardware_reset"]
  end

  it "does not offer provider-backed actions for VmHosts without a provider api" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2", provider_name: "other", server_identifier: "1").subject
    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(find_by_id("action-list").all("a").map(&:text)).not_to include("Hardware Reset", "Power On", "Power Status")

    dont_raise_admin_errors do
      %w[reset power_on power_status].each do |key|
        visit "/model/VmHost/#{vmh.ubid}/#{key}"
        expect(page.title).to eq "Ubicloud Admin - File Not Found"
      end
    end
  end

  it "supports powering on VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    allow(Config).to receive_messages(
      hetzner_connection_string: "https://robot-ws.your-server.de",
      hetzner_user: "user1",
      hetzner_password: "pass",
    )
    stub_request(:get, "https://robot-ws.your-server.de/reset/123").to_return(status: 200, body: JSON.generate(reset: {operating_status: "shut off"}))
    stub_request(:post, "https://robot-ws.your-server.de/reset/123").with(body: "type=power").to_return(status: 200, body: "")

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    click_link "Power On"
    click_button "Power On"
    expect(page).to have_flash_notice("Power on requested for VmHost")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
  end

  it "supports enabling the rescue system of Hetzner VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    allow(Config).to receive_messages(
      hetzner_connection_string: "https://robot-ws.your-server.de",
      hetzner_user: "user1",
      hetzner_password: "pass",
    )
    ssh_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA ops"
    stub_request(:get, "https://robot-ws.your-server.de/key")
      .to_return(status: 200, body: JSON.generate([{key: {name: "ops", fingerprint: "aa:bb", data: ssh_key}}]))
    rescue_request = stub_request(:post, "https://robot-ws.your-server.de/boot/123/rescue")
      .with(body: "os=linux&authorized_key=65%3Aab%3A37%3Ad3%3A1a%3A46%3Adb%3A4f%3A63%3Ac2%3A36%3A1f%3A82%3A93%3A87%3Ad6")
      .to_return(status: 200, body: "")

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    click_link "Enable Rescue"
    select "ops (aa:bb)", from: "SSH key"
    click_button "Enable Rescue"
    expect(page).to have_flash_notice("Rescue system enabled for the next boot of VmHost")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(rescue_request).to have_been_requested
  end

  it "does not offer enabling the rescue system for non-Hetzner VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::LEASEWEB_PROVIDER_NAME
    end
    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(find_by_id("action-list").all("a").map(&:text)).to include("Power On")
    expect(find_by_id("action-list").all("a").map(&:text)).not_to include("Enable Rescue")

    dont_raise_admin_errors do
      visit "/model/VmHost/#{vmh.ubid}/enable_rescue"
      expect(page.title).to eq "Ubicloud Admin - File Not Found"
    end
  end

  it "supports showing power status of VmHosts" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    HostProvider.create do
      it.id = vmh.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    allow(Config).to receive_messages(
      hetzner_connection_string: "https://robot-ws.your-server.de",
      hetzner_user: "user1",
      hetzner_password: "pass",
    )
    stub_request(:get, "https://robot-ws.your-server.de/reset/123").to_return(status: 200, body: JSON.generate(reset: {operating_status: "shut off"}))

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    click_link "Power Status"
    expect(page).to have_content("Power status: shut off")
  end

  describe "VmHost reinstall_os action" do
    let(:provider_name) { HostProvider::HETZNER_PROVIDER_NAME }
    let(:confirmation_label) { "Host UBID or IP address (ALL DISKS ON THIS HOST WILL BE WIPED)" }
    let(:vmh) {
      host = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
      HostProvider.create do
        it.id = host.id
        it.server_identifier = "123"
        it.provider_name = provider_name
      end
      host.strand.update(label: "wait")
      host
    }

    it "supports reinstalling the OS of a Hetzner VmHost" do
      fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
      click_button "Show Object"
      expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

      click_link "Reinstall OS"
      fill_in confirmation_label, with: vmh.ubid
      expect(Clog).to receive(:emit).with("VmHost OS reinstall requested", {vm_host_os_reinstall_requested: {ubid: vmh.ubid, os_image: nil, admin: "admin"}}).and_call_original
      click_button "Reinstall OS"
      expect(page).to have_flash_notice("OS reinstall scheduled for VmHost")
      expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
      expect(vmh.reinstall_os_set?(cached: false)).to be true
      expect(vmh.strand.reload.stack.last["install_os"]).to be true
      expect(vmh.reload.allocation_state).to eq("draining")
    end

    it "accepts an IP address confirmation and an OS image for an unavailable VmHost" do
      vmh.strand.update(label: "unavailable")

      visit "/model/VmHost/#{vmh.ubid}/reinstall_os"
      fill_in confirmation_label, with: "127.0.0.2"
      fill_in "OS image", with: "Debian-1305-trixie-amd64-base.tar.zst"
      click_button "Reinstall OS"
      expect(page).to have_flash_notice("OS reinstall scheduled for VmHost")
      expect(vmh.reinstall_os_set?(cached: false)).to be true
      expect(vmh.strand.reload.stack.last["install_os"]).to eq("Debian-1305-trixie-amd64-base.tar.zst")
      expect(vmh.reload.allocation_state).to eq("draining")
    end

    it "rejects a reinstall with a confirmation that does not match" do
      dont_raise_admin_errors do
        visit "/model/VmHost/#{vmh.ubid}/reinstall_os"
        fill_in confirmation_label, with: "other"
        click_button "Reinstall OS"
        expect(page).to have_content "InvalidRequest: Confirmation does not match the host UBID or IP address"
      end

      expect(vmh.reinstall_os_set?(cached: false)).to be false
      expect(vmh.strand.reload.stack.last["install_os"]).to be false
      expect(vmh.reload.allocation_state).to eq("unprepared")
    end

    it "rejects reinstalling the OS of a VmHost with active VMs" do
      fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
      click_button "Show Object"
      click_link "Reinstall OS"
      vm1 = create_vm(vm_host_id: vmh.id)
      vm2 = create_vm(vm_host_id: vmh.id)
      create_vm(vm_host_id: vmh.id, display_state: "deleting")
      active_ubids = [vm1, vm2].sort_by(&:id).map(&:ubid)

      fill_in confirmation_label, with: vmh.ubid
      dont_raise_admin_errors do
        click_button "Reinstall OS"
        expect(page).to have_content "Host has 2 active VM(s): #{active_ubids.join(", ")}"
      end

      expect(vmh.reinstall_os_set?(cached: false)).to be false
      expect(vmh.reload.allocation_state).to eq("unprepared")
    end

    it "rejects the reinstall while the VmHost strand is elsewhere" do
      vmh.strand.update(label: "start")

      visit "/model/VmHost/#{vmh.ubid}/reinstall_os"
      fill_in confirmation_label, with: vmh.ubid
      dont_raise_admin_errors do
        click_button "Reinstall OS"
        expect(page).to have_content "Host strand is at start or running; retry when it is idle at wait or unavailable"
      end

      expect(vmh.reinstall_os_set?(cached: false)).to be false
      expect(vmh.reload.allocation_state).to eq("unprepared")
    end

    it "rejects the reinstall while the VmHost strand is running" do
      vmh.strand.update(lease: Time.now + 60)

      visit "/model/VmHost/#{vmh.ubid}/reinstall_os"
      fill_in confirmation_label, with: vmh.ubid
      dont_raise_admin_errors do
        click_button "Reinstall OS"
        expect(page).to have_content "Host strand is at wait or running; retry when it is idle at wait or unavailable"
      end

      expect(vmh.reinstall_os_set?(cached: false)).to be false
      expect(vmh.strand.reload.stack.last["install_os"]).to be false
      expect(vmh.reload.allocation_state).to eq("unprepared")
    end

    context "when the host is not on Hetzner" do
      let(:provider_name) { HostProvider::LEASEWEB_PROVIDER_NAME }

      it "does not offer OS reinstall" do
        fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
        click_button "Show Object"
        expect(find_by_id("action-list").all("a").map(&:text)).not_to include("Reinstall OS")

        dont_raise_admin_errors do
          visit "/model/VmHost/#{vmh.ubid}/reinstall_os"
          expect(page.title).to eq "Ubicloud Admin - File Not Found"
        end
      end
    end
  end

  it "supports provisioning spare GitHubRunners for all runners on a VmHost" do
    vmh = create_vm_host
    ins = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: Project.create(name: "test").id)
    create_vm(vm_host_id: vmh.id, name: "customer-vm")
    2.times do |i|
      runner_vm = create_vm(vm_host_id: vmh.id, name: "runner-vm-#{i}")
      GithubRunner.create(repository_name: "test-repo-#{i}", label: "ubicloud", installation_id: ins.id, vm_id: runner_vm.id, location_id: runner_vm.location_id)
    end

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    click_button "Provision Spare Runners"
    expect(page).to have_flash_notice("Spare runners provisioned for GitHub runners on this host")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    expect(GithubRunner.where(vm_id: nil).select_order_map([:repository_name, :label]))
      .to eq [["test-repo-0", "ubicloud"], ["test-repo-1", "ubicloud"]]
  end

  it "supports moving VmHost to a non-github location and downloading boot images" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    target_location = Location[Location::HETZNER_HEL1_ID]

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"

    click_link "Move to Location"
    select target_location.display_name, from: "location"
    click_button "Move to Location"
    expect(page).to have_flash_notice("Location updated and missing boot image downloads started")
    expect(vmh.reload.location_id).to eq target_location.id

    download_strands = Strand.where(prog: "DownloadBootImage").all
    downloaded_names = download_strands.map { it.stack.first["image_name"] }.sort
    expect(downloaded_names).to eq %w[almalinux-10 almalinux-9 debian-12 debian-13 github-ubuntu-2204 github-ubuntu-2404 postgres-ubuntu-2204 postgres-ubuntu-2604 ubuntu-jammy ubuntu-noble ubuntu-resolute].freeze
  end

  it "supports moving VmHost to github-runners location and downloading github images" do
    vmh = Prog::Vm::HostNexus.assemble("127.0.0.2").subject
    target_location = Location[Location::GITHUB_RUNNERS_ID]

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"

    click_link "Move to Location"
    select target_location.display_name, from: "location"
    click_button "Move to Location"
    expect(page).to have_flash_notice("Location updated and missing boot image downloads started")
    expect(vmh.reload.location_id).to eq target_location.id

    download_strands = Strand.where(prog: "DownloadBootImage").all
    downloaded_names = download_strands.map { it.stack.first["image_name"] }.sort
    expect(downloaded_names).to eq %w[github-ubuntu-2204 github-ubuntu-2404].freeze
  end

  it "shows information on presigned certs" do
    click_link "Presigned Certs Info"
    expect(page.title).to eq "Ubicloud Admin - Presigned Certs"

    expect(page.all("table.presigned-certs tbody td").map(&:text)).to eq [
      "presigned_postgres_cert", "0", "", "",
      "presigned_load_balancer_cert", "0", "", "",
    ]

    t1 = Time.local(2026, 8, 13, 12)
    DB[:presigned_postgres_cert].insert(
      postgres_resource_id: PostgresResource.generate_uuid,
      cert_id: Cert.create(hostname: "test.example.com").id,
      created_at: t1,
    )

    page.refresh
    expect(page.all("table.presigned-certs tbody td").map(&:text)).to eq [
      "presigned_postgres_cert", "1", t1.strftime("%F %T"), t1.strftime("%F %T"),
      "presigned_load_balancer_cert", "0", "", "",
    ]

    t2 = Time.local(2026, 8, 14, 12)
    DB[:presigned_postgres_cert].insert(
      postgres_resource_id: PostgresResource.generate_uuid,
      cert_id: Cert.create(hostname: "test.example.com").id,
      created_at: t2,
    )

    page.refresh
    expect(page.all("table.presigned-certs tbody td").map(&:text)).to eq [
      "presigned_postgres_cert", "2", t1.strftime("%F %T"), t2.strftime("%F %T"),
      "presigned_load_balancer_cert", "0", "", "",
    ]
  end

  it "shows count of precreated github repository buckets on presigned certs page" do
    click_link "Presigned Certs Info"
    expect(page.all("table.github-repository-buckets tbody td").map(&:text)).to eq ["github_repository_bucket_pool", "0"]

    2.times { GithubRepositoryBucketPool.create(access_key: "ak-#{it}", secret_key: "sk-#{it}") }
    page.refresh
    expect(page.all("table.github-repository-buckets tbody td").map(&:text)).to eq ["github_repository_bucket_pool", "2"]
  end

  it "supports force creating a VM on a VmHost" do
    vmh = create_vm_host
    BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "1", size_gib: 14, activated_at: Time.now)
    project = Project.create(name: "force-vm-project")

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    click_link "Force Create VM"
    fill_in "project_id", with: project.ubid
    fill_in "public_key", with: "ssh-ed25519 key"
    fill_in "name", with: "forced-vm"
    select "standard-2", from: "size"
    select "ubuntu-jammy", from: "boot_image"
    click_button "Force Create VM"
    expect(page).to have_flash_notice("VM creation scheduled")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    vm = Vm[name: "forced-vm"]
    expect(vm).not_to be_nil
    expect(vm.project_id).to eq project.id
    expect(vm.boot_image).to eq "ubuntu-jammy"
    expect(vm.location_id).to eq vmh.location_id
    expect(vm.arch).to eq vmh.arch
    expect(vm.ip4_enabled).to be true
    expect(Strand[vm.id].stack.first["force_host_id"]).to eq vmh.id
    expect(vm.vm_storage_volumes.map(&:size_gib)).to eq [40]
  end

  it "supports force creating a VM with a custom storage size on a VmHost" do
    vmh = create_vm_host
    BootImage.create(vm_host_id: vmh.id, name: "github-ubuntu-2404", version: "1", size_gib: 75, activated_at: Time.now)
    project = Project.create(name: "force-vm-project")

    visit "/model/VmHost/#{vmh.ubid}/force_create_vm"
    fill_in "project_id", with: project.ubid
    fill_in "public_key", with: "ssh-ed25519 key"
    fill_in "name", with: "forced-vm"
    select "standard-2", from: "size"
    select "github-ubuntu-2404", from: "boot_image"
    fill_in "storage_size_gib", with: "75"
    click_button "Force Create VM"
    expect(page).to have_flash_notice("VM creation scheduled")

    vm = Vm[name: "forced-vm"]
    expect(vm.vm_storage_volumes.map(&:size_gib)).to eq [75]
  end

  it "offers burstable sizes for force-create VM only when host accepts slices" do
    no_slices = create_vm_host(accepts_slices: false)
    BootImage.create(vm_host_id: no_slices.id, name: "ubuntu-jammy", version: "1", size_gib: 14, activated_at: Time.now)
    visit "/model/VmHost/#{no_slices.ubid}/force_create_vm"
    expect(page.all("select[name=size] option").map(&:text)).not_to include("burstable-1")

    with_slices = create_vm_host(accepts_slices: true)
    BootImage.create(vm_host_id: with_slices.id, name: "ubuntu-jammy", version: "1", size_gib: 14, activated_at: Time.now)
    visit "/model/VmHost/#{with_slices.ubid}/force_create_vm"
    expect(page.all("select[name=size] option").map(&:text)).to include("burstable-1")
  end

  it "deduplicates boot image options across versions in force-create VM form" do
    vmh = create_vm_host
    BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "1", size_gib: 14, activated_at: Time.now)
    BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "2", size_gib: 14, activated_at: Time.now)
    BootImage.create(vm_host_id: vmh.id, name: "debian-12", version: "1", size_gib: 14, activated_at: Time.now)
    visit "/model/VmHost/#{vmh.ubid}/force_create_vm"
    expect(page.all("select[name=boot_image] option").map(&:text)).to eq %w[debian-12 ubuntu-jammy].freeze
  end

  it "rejects force-create VM when project UBID is invalid" do
    vmh = create_vm_host
    BootImage.create(vm_host_id: vmh.id, name: "ubuntu-jammy", version: "1", size_gib: 14, activated_at: Time.now)

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"

    click_link "Force Create VM"
    fill_in "project_id", with: "not-a-ubid"
    fill_in "public_key", with: "ssh-ed25519 key"
    select "standard-2", from: "size"
    select "ubuntu-jammy", from: "boot_image"
    click_button "Force Create VM"
    expect(page).to have_flash_error("Invalid parameter submitted: project_id")
    expect(Vm.count).to eq 0
  end

  it "supports downloading a boot image on a VmHost" do
    vmh = create_vm_host

    fill_in "UBID, UUID, or prefix:term", with: vmh.ubid
    click_button "Show Object"

    click_link "Download Boot Image"
    select "ubuntu-jammy", from: "image_name"
    fill_in "version", with: "20240701"
    click_button "Download Boot Image"
    expect(page).to have_flash_notice("Boot image download scheduled")
    expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"

    st = Strand.first(prog: "DownloadBootImage")
    expect(st.stack.first.values_at("subject_id", "image_name", "version")).to eq [vmh.id, "ubuntu-jammy", "20240701"]
  end

  it "downloads the default boot image version when no version is given" do
    vmh = create_vm_host

    visit "/model/VmHost/#{vmh.ubid}/download_boot_image"
    select "ubuntu-jammy", from: "image_name"
    click_button "Download Boot Image"
    expect(page).to have_flash_notice("Boot image download scheduled")

    st = Strand.first(prog: "DownloadBootImage")
    expect(st.stack.first["version"]).to be_nil
  end

  it "only offers boot images available for the architecture of the VmHost" do
    vmh = create_vm_host(arch: "arm64")

    visit "/model/VmHost/#{vmh.ubid}/download_boot_image"
    image_names = page.all("select[name=image_name] option").map(&:text)
    expect(image_names).to include("ubuntu-jammy")
    expect(image_names).not_to include("kubernetes-v1_35")
  end

  it "rejects boot image download for an unknown version" do
    vmh = create_vm_host

    dont_raise_admin_errors do
      visit "/model/VmHost/#{vmh.ubid}/download_boot_image"
      select "ubuntu-jammy", from: "image_name"
      fill_in "version", with: "20200101"
      click_button "Download Boot Image"
      expect(page).to have_content "InvalidRequest: invalid version for boot image"
    end

    expect(Strand.first(prog: "DownloadBootImage")).to be_nil
  end

  it "supports provisioning spare GitHubRunner" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: Project.create(name: "test").id)
    ghr = GithubRunner.create(repository_name: "test-repo", label: "ubicloud", installation_id: ins.id)

    fill_in "UBID, UUID, or prefix:term", with: ghr.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - GithubRunner #{ghr.ubid}"

    expect(GithubRunner.count).to eq 1
    click_button "Provision Spare Runner"
    expect(page).to have_flash_notice("Spare runner provisioned")
    expect(page.title).to eq "Ubicloud Admin - GithubRunner #{ghr.ubid}"
    expect(GithubRunner.count).to eq 2
    expect(GithubRunner.select_map([:repository_name, :label, :installation_id])).to eq([["test-repo", "ubicloud", ins.id]] * 2)
  end

  it "supports destroying GitHubRunner only after a spare runner is provisioned" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: Project.create(name: "test").id)
    ghr = GithubRunner.create(repository_name: "test-repo", label: "ubicloud", installation_id: ins.id)
    Strand.create_with_id(ghr, prog: "Github::GithubRunnerNexus", label: "wait")

    visit "/model/GithubRunner/#{ghr.ubid}"
    expect(page).to have_no_link "Destroy Runner"
    expect { visit "/model/GithubRunner/#{ghr.ubid}/destroy" }.to raise_error(RuntimeError, "admin route not handled: /model/GithubRunner/#{ghr.ubid}/destroy")

    ghr.incr_spare_runner_provisioned
    visit "/model/GithubRunner/#{ghr.ubid}"
    click_link "Destroy Runner"
    click_button "Destroy Runner"
    expect(page).to have_flash_notice("Destroy scheduled for GithubRunner")
    expect(page.title).to eq "Ubicloud Admin - GithubRunner #{ghr.ubid}"
    expect(ghr.reload.destroy_set?(cached: false)).to be true
  end

  it "shows workflow job for github runner as extra" do
    workflow_job = {id: 60587328050, name: "ubicloud-standard-2", status: "in_progress"}
    installation_id = GithubInstallation.create(installation_id: 123, name: "ubicloud", type: "User").id
    runner = GithubRunner.create(repository_name: "ubicloud/ubicloud", label: "ubicloud-standard-2", installation_id:, workflow_job:)
    visit "/model/GithubRunner/#{runner.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubRunner #{runner.ubid}"
    expect(page.all(".workflow-job-table td").map(&:text))
      .to eq ["id", "60587328050", "name", "ubicloud-standard-2", "status", "in_progress"]
  end

  it "does not show workflow job for github runner as extra if job_id is set" do
    workflow_job = {id: 60587328050, name: "ubicloud-standard-2", status: "in_progress"}
    installation_id = GithubInstallation.create(installation_id: 123, name: "ubicloud", type: "User").id
    runner = GithubRunner.create(repository_name: "ubicloud/ubicloud", label: "ubicloud-standard-2", installation_id:, workflow_job:, job_id: 60587328050)
    visit "/model/GithubRunner/#{runner.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubRunner #{runner.ubid}"
    expect(page.all(".workflow-job-table")).to be_empty
  end

  it "allows browsing and searching GithubRepository" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)

    click_link "GithubRepository"
    expect(page.title).to eq "Ubicloud Admin - GithubRepository - Browse"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["test-org/test-repo", repo.created_at.to_s, repo.last_job_at.to_s]

    click_link repo.name
    expect(page.title).to eq "Ubicloud Admin - GithubRepository #{repo.ubid}"

    click_link "Ubicloud Admin"
    click_link "GithubRepository"
    click_link "Search"
    fill_in "Installation", with: ins.ubid
    fill_in "Created at", with: repo.created_at.strftime("%Y-%m")
    click_button "Search"
    expect(page.all("#autoforme_content td").map(&:text)).to eq ["test-org/test-repo", repo.created_at.to_s, repo.last_job_at.to_s]
  end

  it "links to GitHub page for GithubInstallation" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    visit "/model/GithubInstallation/#{ins.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{ins.ubid}"
    expect(page).to have_link "GitHub Page"

    page.driver.get "/model/GithubInstallation/#{ins.ubid}/github_page"
    expect(page.driver.response.status).to eq 302
    expect(page.driver.response.headers["Location"]).to eq "http://github.com/test-org"
  end

  it "supports force stopping selected resources for GithubInstallation" do
    project = Project.create(name: "test")
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization", project_id: project.id)
    repository = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)
    Strand.create_with_id(repository, prog: "Github::GithubRepositoryNexus", label: "wait")
    runner = GithubRunner.create(installation_id: ins.id, repository_name: repository.name, label: "ubicloud")
    Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "start")
    workflow_run = GithubActiveWorkflowRun.create(installation_id: ins.id, repository_id: repository.id, repository_name: repository.name, run_id: 111, run_attempt: 1, create_date: Date.today, event: "push", status: "queued", display_title: "CI", actor_login: "al", cache_scope: "main")
    Strand.create_with_id(workflow_run, prog: "Github::GithubActiveWorkflowRunNexus", label: "wait")
    private_subnet = Prog::Vnet::SubnetNexus.assemble(project.id, allow_only_ssh: true).subject
    ins.add_private_subnet(private_subnet)
    firewall = private_subnet.firewalls.first

    visit "/model/GithubInstallation/#{ins.ubid}"
    click_link "Force Stop Resources"
    expect(page.all(:checkbox).select(&:checked?).map(&:value)).to eq %w[runners repositories active_workflow_runs private_subnets]
    uncheck "repositories"
    uncheck "private_subnets"
    click_button "Force Stop Resources"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{ins.ubid}"
    expect(page).to have_flash_notice "Force stop scheduled for selected resources of GitHub installation"
    expect(runner.semaphores_dataset.select_order_map(:name)).to eq ["destroy", "skip_deregistration"]
    expect(workflow_run.semaphores_dataset.select_order_map(:name)).to eq ["destroy"]
    expect(repository.semaphores_dataset.select_order_map(:name)).to eq []
    expect(private_subnet.destroy_set?(cached: false)).to be false
    expect(firewall).to exist

    click_link "Force Stop Resources"
    uncheck "runners"
    uncheck "active_workflow_runs"
    click_button "Force Stop Resources"
    expect(page).to have_flash_notice "Force stop scheduled for selected resources of GitHub installation"
    expect(runner.semaphores_dataset.select_order_map(:name)).to eq ["destroy", "skip_deregistration"]
    expect(workflow_run.semaphores_dataset.select_order_map(:name)).to eq ["destroy"]
    expect(repository.semaphores_dataset.select_order_map(:name)).to eq ["destroy"]
    expect(private_subnet.destroy_set?(cached: false)).to be true
    expect(firewall).not_to exist

    click_link "Force Stop Resources"
    page.all(:checkbox).each(&:uncheck)
    click_button "Force Stop Resources"
    expect(page).to have_flash_error "Invalid parameter submitted: resources"
  end

  it "supports moving GithubInstallation to US" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repository = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)
    Strand.create(prog: "Github::GithubRepositoryNexus", label: "wait") { it.id = repository.id }

    visit "/model/GithubInstallation/#{ins.ubid}"
    click_link "Move to US"
    click_button "Move to US"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{ins.ubid}"
    expect(page).to have_flash_notice "Moved GitHub installation to US and scheduled cache resets for its repositories"
    expect(ins.reload.allocator_preferences).to eq({"family_filter" => ["premium", "standard"], "location_filter" => [Location::LEASEWEB_WDC02_ID]})
    expect(repository.reload.semaphores.map(&:name)).to eq ["reset_blob_storage"]
  end

  it "supports setting extra cache storage for GithubRepository" do
    project = Project.create(name: "test")
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization", project_id: project.id)
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)

    visit "/model/GithubRepository/#{repo.ubid}"
    click_link "Set Extra Cache Storage"
    expect(page).to have_field("extra_cache_storage_gib", placeholder: "GiB on top of the 100 GiB default, blank for none")
    fill_in "extra_cache_storage_gib", with: "300"
    click_button "Set Extra Cache Storage"
    expect(page.title).to eq "Ubicloud Admin - GithubRepository #{repo.ubid}"
    expect(page).to have_flash_notice "Set extra cache storage"
    expect(repo.reload.extra_cache_storage_gib).to eq 300
    expect(repo.active_billing_record.amount).to eq 300

    click_link "Set Extra Cache Storage"
    expect(page).to have_field("extra_cache_storage_gib", with: "300")
    fill_in "extra_cache_storage_gib", with: ""
    click_button "Set Extra Cache Storage"
    expect(page).to have_flash_notice "Set extra cache storage"
    expect(repo.reload.extra_cache_storage_gib).to be_nil
  end

  it "links to GitHub page for GithubRepository" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)
    visit "/model/GithubRepository/#{repo.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubRepository #{repo.ubid}"
    expect(page).to have_link "GitHub Page"

    page.driver.get "/model/GithubRepository/#{repo.ubid}/github_page"
    expect(page.driver.response.status).to eq 302
    expect(page.driver.response.headers["Location"]).to eq "http://github.com/test-org/test-repo"
  end

  it "supports showing job log for GithubRepository" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)

    visit "/model/GithubRepository/#{repo.ubid}"
    expect(page.title).to eq "Ubicloud Admin - GithubRepository #{repo.ubid}"

    click_link "Show Job Log"
    expect(page.title).to eq "Ubicloud Admin - GithubRepository #{repo.ubid}"

    fill_in "job_ids", with: " "
    click_button "Show Job Log"
    expect(page).to have_flash_error("Invalid parameter submitted: job_ids")

    client = double
    expect(Github).to receive(:installation_client).and_return(client)
    expect(client).to receive(:workflow_run_job_logs).with("test-org/test-repo", 12345).and_return("https://example.com/logs/12345")

    fill_in "job_ids", with: "12345"
    click_button "Show Job Log"
    expect(page).to have_link("Job 12345: Show Log", href: "https://example.com/logs/12345")
  end

  it "supports showing job logs for multiple job ids for GithubRepository" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)

    visit "/model/GithubRepository/#{repo.ubid}"
    click_link "Show Job Log"

    client = double
    expect(Github).to receive(:installation_client).and_return(client)
    expect(client).to receive(:workflow_run_job_logs).with("test-org/test-repo", 12345).and_return("https://example.com/logs/12345")
    expect(client).to receive(:workflow_run_job_logs).with("test-org/test-repo", 99999).and_raise(Octokit::NotFound)

    fill_in "job_ids", with: "12345, , 99999, bad,"
    click_button "Show Job Log"
    expect(page).to have_link("Job 12345: Show Log", href: "https://example.com/logs/12345")
    expect(page).to have_content("Job 99999: Octokit::NotFound: Octokit::NotFound")
    expect(page).to have_content("Job bad: invalid job ID")
  end

  it "shows GitHub error for GithubRepository when job id is deprecated" do
    ins = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization")
    repo = GithubRepository.create(name: "test-org/test-repo", installation_id: ins.id)

    visit "/model/GithubRepository/#{repo.ubid}"
    click_link "Show Job Log"

    client = double
    expect(Github).to receive(:installation_client).and_return(client)
    expect(client).to receive(:workflow_run_job_logs).with("test-org/test-repo", 99999).and_raise(Octokit::Deprecated)

    fill_in "job_ids", with: "99999"
    click_button "Show Job Log"
    expect(page).to have_content("Job 99999: Octokit::Deprecated: Octokit::Deprecated")
  end

  it "supports suspending and unsuspending Accounts" do
    account = create_account(with_project: false)
    fill_in "UBID, UUID, or prefix:term", with: account.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"

    expect(account.suspended_at).to be_nil
    click_link "Suspend"
    click_button "Suspend"
    expect(page).to have_flash_notice("Account suspended")
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(account.reload.suspended_at).not_to be_nil

    click_link "Unsuspend"
    click_button "Unsuspend"
    expect(page).to have_flash_notice("Account unsuspended")
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(account.reload.suspended_at).to be_nil
  end

  it "supports setting the project limit of Accounts" do
    account = create_account(with_project: false)
    fill_in "UBID, UUID, or prefix:term", with: account.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(object_data[:project_limit]).to eq "10"

    click_link "Set Project Limit"
    fill_in "project_limit", with: "25"
    click_button "Set Project Limit"
    expect(page).to have_flash_notice("Set project limit")
    expect(page.title).to eq "Ubicloud Admin - Account #{account.ubid}"
    expect(account.reload.project_limit).to eq 25
    expect(object_data[:project_limit]).to eq "25"
  end

  it "supports resolving Pages" do
    p = Prog::PageNexus.assemble("XYZ has an expired deadline!", ["Deadline"], Vm.generate_ubid.to_s, resource_id: nil).subject

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"

    expect(p.semaphores_dataset.select_map(:name)).to eq []
    PageSnooze.create(page_id: p.id, snooze_until: Time.now + 3600, snoozed_by: "admin", note: "flapping")
    click_link "Resolve"
    click_button "Resolve"
    expect(page).to have_flash_notice("Resolve scheduled for Page")
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"
    expect(p.semaphores_dataset.select_map(:name)).to eq ["resolve"]
    # A resolve by an operator ends the snooze, else the snooze would hold the page open.
    expect(Page.active.snoozed.all).to be_empty
  end

  it "supports retriggering Pages" do
    p = Prog::PageNexus.assemble("XYZ has an expired deadline!", ["Deadline"], Vm.generate_ubid.to_s, resource_id: nil).subject

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"

    expect(p.semaphores_dataset.select_map(:name)).to eq []
    click_link "Retrigger"
    click_button "Retrigger"
    expect(page).to have_flash_notice("Retrigger scheduled for Page")
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"
    expect(p.semaphores_dataset.select_map(:name)).to eq ["retrigger"]
  end

  it "supports snoozing Pages and lists snoozes on the Page detail page" do
    p = Prog::PageNexus.assemble("XYZ has an expired deadline!", ["Deadline"], Vm.generate_ubid.to_s, resource_id: nil).subject

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"
    expect(page).to have_no_css ".page-snooze-table"

    click_link "Snooze"
    fill_in "minutes", with: 90
    fill_in "note", with: "waiting for replication to catch up"
    click_button "Snooze"
    expect(page).to have_flash_notice("Page snoozed")
    expect(page.title).to eq "Ubicloud Admin - Page #{p.ubid}"

    snooze = PageSnooze.first
    expect(snooze.page_id).to eq p.id
    expect(snooze.snoozed_by).to eq "admin"
    expect(snooze.note).to eq "waiting for replication to catch up"
    expect(snooze.snooze_until).to be_within(60).of(Time.now + 90 * 60)

    visit "/model/Page/#{p.ubid}"
    expect(page.all(".page-snooze-table td").map(&:text)).to eq [
      "admin",
      snooze.created_at.strftime("%F %T"),
      snooze.snooze_until.strftime("%F %T"),
      "waiting for replication to catch up",
    ]

    # Both snoozes get the same transaction timestamp. Change created_at to
    # put them in order.
    snooze.update(created_at: Time.now - 3600)
    visit "/model/Page/#{p.ubid}/snooze"
    fill_in "minutes", with: 30
    fill_in "note", with: "second snooze"
    click_button "Snooze"

    visit "/model/Page/#{p.ubid}"
    notes = page.all(".page-snooze-table td:last-child").map(&:text)
    expect(notes).to eq ["second snooze", "waiting for replication to catch up"]
  end

  it "shows the IP, provider and server number of the hosts on a HostPacketLoss Page" do
    a = create_vm_host
    c = create_vm_host
    a.sshable.update(host: "192.0.2.1")
    c.sshable.update(host: "192.0.2.3")
    HostProvider.create do
      it.id = a.id
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
      it.server_identifier = "111"
    end
    p = Prog::PageNexus.assemble("Packet loss on 1 of 2 hosts", ["HostPacketLoss", Location::HETZNER_FSN1_ID, "fsn1-dc8"], [], resource_id: Location::HETZNER_FSN1_ID, severity: "warning", extra_data: {"hosts" => [{"ubid" => a.ubid, "loss_percent" => 0.25, "since" => "2026-12-14T09:35:12Z", "probed_links" => ["0.3% #{c.ubid} fsn1-dc8"], "bystander" => true}], "unaffected" => [{"ubid" => c.ubid, "loss_percent" => 0.02}]}).subject

    visit "/model/Page/#{p.ubid}"

    expect(page.all(".page-affected-hosts-table thead th").map(&:text)).to eq ["Host", "Loss %", "Bystander", "IP", "Provider", "Server Number"]
    expect(page.all(".page-affected-hosts-table tbody tr").map { it.all("td").map(&:text) }).to eq [[a.ubid, "0.25", "yes", "192.0.2.1", "hetzner", "111"]]
    expect(page.all(".page-unaffected-hosts-table thead th").map(&:text)).to eq ["Host", "Loss %", "IP", "Provider", "Server Number"]
    expect(page.all(".page-unaffected-hosts-table tbody tr").map { it.all("td").map(&:text) }).to eq [[c.ubid, "0.02", "192.0.2.3", "", ""]]

    within(".page-affected-hosts-table") { click_link a.ubid }
    expect(page.title).to eq "Ubicloud Admin - VmHost #{a.ubid}"
  end

  it "shows the hosts of a HostPacketLoss Page written without unaffected hosts" do
    a = create_vm_host
    p = Prog::PageNexus.assemble("packet loss", ["HostPacketLoss", Location::HETZNER_FSN1_ID, "fsn1-dc8"], [], resource_id: Location::HETZNER_FSN1_ID, severity: "warning", extra_data: {"hosts" => [{"ubid" => a.ubid, "loss_percent" => 0.2, "since" => "2026-12-14T09:35:12Z"}]}).subject

    visit "/model/Page/#{p.ubid}"

    expect(page.all(".page-affected-hosts-table tbody tr").map { it.all("td").map(&:text) }).to eq [[a.ubid, "0.2", "", "", "", ""]]
    expect(page).to have_content "No data available for Unaffected Hosts table"
  end

  it "shows no host tables on other Pages" do
    p = Prog::PageNexus.assemble("some problem", ["Deadline"], [], resource_id: nil, extra_data: {"hosts" => [{"ubid" => VmHost.generate_ubid.to_s, "loss_percent" => 0.2}]}).subject

    visit "/model/Page/#{p.ubid}"

    expect(page).to have_no_css(".page-affected-hosts-table")
    expect(page).to have_no_css(".page-unaffected-hosts-table")
    expect(page).to have_no_content "Unaffected Hosts"
  end

  it "limits a Page snooze to 2 days" do
    p = Prog::PageNexus.assemble("XYZ has an expired deadline!", ["Deadline"], Vm.generate_ubid.to_s, resource_id: nil).subject

    visit "/model/Page/#{p.ubid}/snooze"
    fill_in "minutes", with: 2881
    fill_in "note", with: "too long"
    click_button "Snooze"
    expect(page).to have_flash_notice("Page snoozed")
    expect(PageSnooze.first.snooze_until).to be_within(60).of(Time.now + 2880 * 60)
  end

  it "does not offer the snooze action for a resolved Page" do
    p = Prog::PageNexus.assemble("XYZ has an expired deadline!", ["Deadline"], Vm.generate_ubid.to_s, resource_id: nil).subject

    visit "/model/Page/#{p.ubid}"
    expect(page).to have_link "Snooze"

    p.resolve(notify: false)
    visit "/model/Page/#{p.ubid}"
    expect(page).to have_no_link "Snooze"
    expect { visit "/model/Page/#{p.ubid}/snooze" }.to raise_error(RuntimeError, "admin route not handled: /model/Page/#{p.ubid}/snooze")
    expect(PageSnooze.count).to eq 0
  end

  it "supports adding credit to Projects" do
    p = Project.create(name: "Default")

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"

    click_link "Add credit"
    expect(page.find_field("credit")["step"]).to eq "0.01"
    fill_in "name", with: "Good behavior"
    fill_in "credit", with: "50.0"
    click_button "Add credit"

    expect(page).to have_flash_notice("Added credit")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    rc = ResourceCredit.all
    expect(rc.length).to eq 1
    rc = rc.first
    expect(rc.project_id).to eq p.id
    expect(rc.amount).to eq 50
    expect(rc.name).to eq "Good behavior"
    t = Time.now.utc
    expect(rc.active_from).to eq Time.utc(t.year, t.month)
  end

  it "supports updating name of ResourceCredit" do
    p = Project.create(name: "Default")
    rc = ResourceCredit.create(project_id: p.id, name: "Old name", amount: 10, active_from: Time.utc(2026, 1))

    fill_in "UBID, UUID, or prefix:term", with: rc.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - ResourceCredit #{rc.ubid}"

    click_link "Update Name"
    expect(page).to have_field("name", with: "Old name")
    fill_in "name", with: "New name"
    click_button "Update Name"

    expect(page).to have_flash_notice("Updated name")
    expect(page.title).to eq "Ubicloud Admin - ResourceCredit #{rc.ubid}"
    expect(rc.reload.name).to eq "New name"
  end

  it "supports updating name of ResourceDiscount" do
    p = Project.create(name: "Default")
    rd = ResourceDiscount.create(project_id: p.id, name: "Old name", discount_percent: 10, active_from: Time.utc(2026, 1))

    fill_in "UBID, UUID, or prefix:term", with: rd.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - ResourceDiscount #{rd.ubid}"

    click_link "Update Name"
    expect(page).to have_field("name", with: "Old name")
    fill_in "name", with: "New name"
    click_button "Update Name"

    expect(page).to have_flash_notice("Updated name")
    expect(page.title).to eq "Ubicloud Admin - ResourceDiscount #{rd.ubid}"
    expect(rd.reload.name).to eq "New name"
  end

  it "supports setting feature flags of Project" do
    p = Project.create(name: "Default")

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"

    click_link "Set Feature Flag"
    path = page.current_path

    [
      ["allocator_diagnostics", "", nil],
      ["aws_alien_runners_ratio", "0.8", 0.8],
      ["enable_m6id", "false", false],
      ["visible_locations", '["eu-central-h1","eu-central-h2"]', ["eu-central-h1", "eu-central-h2"]],
      ["private_locations", '{"hetzner-fsn1": {"access_key": "ak"}}', {"hetzner-fsn1" => {"access_key" => "ak"}}],
    ].each do |name, value, expected_value|
      visit path
      select name, from: "name"
      fill_in "value", with: value
      click_button "Set Feature Flag"
      expect(p.reload.send("get_ff_#{name}")).to eq(expected_value)
      expect(page).to have_flash_notice("Set feature flag")
      expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    end

    dont_raise_admin_errors do
      visit path
      select "free_runner_upgrade_until", from: "name"
      fill_in "value", with: "invalid_json"
      click_button "Set Feature Flag"
      expect(page).to have_content "InvalidRequest: invalid JSON for feature flag value"
    end
  end

  it "allows adding and removing allowed and locked domains for OidcProviders" do
    op = OidcProvider.create(
      display_name: "TestOIDC",
      client_id: "client_id_test",
      client_secret: "client_secret_test",
      url: "http://www.example.com",
      authorization_endpoint: "/fake_oidc/authorize",
      token_endpoint: "/fake_oidc/token",
      userinfo_endpoint: "/fake_oidc/userinfo",
      jwks_uri: "http://www.example.com/fake_oidc/jwks",
    )

    fill_in "UBID, UUID, or prefix:term", with: op.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - OidcProvider #{op.ubid}"
    expect(page.all("#allowed-domains li").map(&:text)).to eq []

    click_link "Add Allowed Domain"

    fill_in "domain", with: "foo.com"
    click_button "Add Allowed Domain"
    expect(page).to have_flash_notice("Added allowed domain")
    expect(op.allowed_domains).to eq ["foo.com"]
    expect(page.all("#allowed-domains li").map(&:text)).to eq ["foo.com"]

    click_link "Remove Allowed Domain"

    select "foo.com"
    click_button "Remove Allowed Domain"
    expect(op.allowed_domains).to eq []
    expect(page).to have_flash_notice("Removed allowed domain")
    expect(page.all("#allowed-domains li").map(&:text)).to eq []

    expect(page.all("#locked-domains li").map(&:text)).to eq []

    click_link "Add Locked Domain"

    fill_in "domain", with: "foo.com"
    click_button "Add Locked Domain"
    expect(page).to have_flash_notice("Added locked domain")
    expect(LockedDomain.where(oidc_provider_id: op.id).select_order_map(:domain)).to eq ["foo.com"]
    expect(page.all("#locked-domains li").map(&:text)).to eq ["foo.com"]

    click_link "Remove Locked Domain"

    select "foo.com"
    click_button "Remove Locked Domain"
    expect(page).to have_flash_notice("Removed locked domain")
    expect(LockedDomain.where(oidc_provider_id: op.id).count).to eq 0
    expect(page.all("#locked-domains li").map(&:text)).to eq []
  end

  it "supports setting quota of Project" do
    p = Project.create(name: "Default")

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"

    click_link "Set Quota"
    path = page.current_path

    # Create a new quota
    select "VmVCpu", from: "resource_type"
    fill_in "value", with: 512
    click_button "Set Quota"
    expect(page).to have_flash_notice("Set quota")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    expect(p.effective_quota_value("VmVCpu")).to eq(512)

    # Update existing quota
    visit path
    select "VmVCpu", from: "resource_type"
    fill_in "value", with: 1024
    click_button "Set Quota"
    expect(page).to have_flash_notice("Set quota")
    expect(p.effective_quota_value("VmVCpu")).to eq(1024)

    # Set quota to zero
    visit path
    select "VmVCpu", from: "resource_type"
    fill_in "value", with: 0
    click_button "Set Quota"
    expect(page).to have_flash_notice("Set quota")
    expect(p.effective_quota_value("VmVCpu")).to eq(0)

    2.times do
      # Remove quota when value is blank
      # Ensure value being blank doesn't add quota
      visit path
      select "VmVCpu", from: "resource_type"
      fill_in "value", with: ""
      click_button "Set Quota"
      expect(page).to have_flash_notice("Set quota")
      expect(p.effective_quota_value("VmVCpu")).to eq(32)
    end
  end

  it "supports updating billing info of Project" do
    p = Project.create(name: "Default")

    fill_in "UBID, UUID, or prefix:term", with: p.ubid
    click_button "Show Object"
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"

    # Action is hidden when Stripe is not enabled
    path = "/model/Project/#{p.ubid}/update_billing_info"
    expect(page).to have_no_link("Update Billing Info")
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")

    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    customers_service = instance_double(Stripe::CustomerService)
    expect(StripeClient).to receive(:customers).and_return(customers_service).at_least(:once)

    # Creates billing info when the project has none
    visit "/model/Project/#{p.ubid}"
    click_link "Update Billing Info"
    expect(page).to have_current_path path, ignore_query: true
    expect(page.find_field("Billing Name").value).to be_nil
    fill_in "Billing Name", with: "ACME Inc."
    fill_in "Billing Email", with: "acme@example.com"
    select "Netherlands", from: "Country"
    fill_in "City", with: "Amsterdam"
    fill_in "Postal Code", with: "1234 AB"
    fill_in "Address", with: "Main Street 1"
    fill_in "Tax ID", with: "NL-123456789B01"
    fill_in "Company Name", with: "ACME"

    expect(customers_service).to receive(:create).with({
      name: "ACME Inc.",
      email: "acme@example.com",
      address: {country: "NL", state: nil, city: "Amsterdam", postal_code: "1234 AB", line1: "Main Street 1", line2: nil},
      metadata: {tax_id: "NL123456789B01", company_name: "ACME", note: ""},
    }).and_return({"id" => "cus_123"})
    expect { click_button "Update Billing Info" }.to change { Strand.where(prog: "ValidateVat").count }.from(0).to(1)
    expect(page).to have_flash_notice("Billing info updated")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    billing_info = p.reload.billing_info
    expect(billing_info.stripe_id).to eq "cus_123"
    expect(Strand.first(prog: "ValidateVat").stack.first["subject_id"]).to eq billing_info.id

    # Prefills form and updates existing billing info without resetting
    # VAT validity when the tax id is unchanged
    billing_info.update(valid_vat: true)
    expect(customers_service).to receive(:retrieve).with("cus_123").at_least(:once).and_return(
      "name" => "ACME Inc.",
      "email" => "acme@example.com",
      "address" => {"line1" => "Main Street 1", "country" => "NL", "city" => "Amsterdam", "postal_code" => "1234 AB"},
      "metadata" => {"tax_id" => "NL123456789B01", "company_name" => "ACME", "note" => ""},
    )
    visit path
    expect(page).to have_field("Billing Name", with: "ACME Inc.")
    expect(page).to have_select("Country", selected: "Netherlands")
    expect(page).to have_field("Tax ID", with: "NL123456789B01")

    fill_in "Billing Name", with: "New Name"
    expect(customers_service).to receive(:update).with("cus_123", {
      name: "New Name",
      email: "acme@example.com",
      address: {country: "NL", state: nil, city: "Amsterdam", postal_code: "1234 AB", line1: "Main Street 1", line2: nil},
      metadata: {tax_id: "NL123456789B01", company_name: "ACME", note: ""},
    })
    expect { click_button "Update Billing Info" }.not_to change { Strand.where(prog: "ValidateVat").count }
    expect(page).to have_flash_notice("Billing info updated")
    expect(billing_info.reload.valid_vat).to be true

    # Resets VAT validity when the tax id changes, without scheduling
    # validation for a blank tax id
    visit path
    fill_in "Tax ID", with: ""
    expect(customers_service).to receive(:update).with("cus_123", {
      name: "ACME Inc.",
      email: "acme@example.com",
      address: {country: "NL", state: nil, city: "Amsterdam", postal_code: "1234 AB", line1: "Main Street 1", line2: nil},
      metadata: {tax_id: "", company_name: "ACME", note: ""},
    })
    expect { click_button "Update Billing Info" }.not_to change { Strand.where(prog: "ValidateVat").count }
    expect(page).to have_flash_notice("Billing info updated")
    expect(billing_info.reload.valid_vat).to be_nil

    visit path
    fill_in "Billing Email", with: "invalid"
    expect(customers_service).to receive(:update).and_raise(Stripe::InvalidRequestError.new("Invalid email address: invalid", "email"))
    expect { click_button "Update Billing Info" }.to raise_error(CloverError, "Invalid email address: invalid")
  end

  it "supports charging the card of a Project" do
    billing_info = BillingInfo.create(stripe_id: "cus_123")
    p = Project.create(name: "Default", billing_info_id: billing_info.id)
    path = "/model/Project/#{p.ubid}/charge_card"
    PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_old", created_at: Time.now - 60)
    PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_new")

    # Action is unavailable when Stripe is not enabled
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")

    expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
    customers_service = instance_double(Stripe::CustomerService)
    expect(StripeClient).to receive(:customers).and_return(customers_service).at_least(:once)
    expect(customers_service).to receive(:retrieve).with("cus_123").and_return({"name" => "ACME Inc.", "address" => {"country" => "US"}}).at_least(:once)
    payment_intents_service = instance_double(Stripe::PaymentIntentService)
    expect(StripeClient).to receive(:payment_intents).and_return(payment_intents_service).at_least(:once)

    # Action is unavailable when the project has no payment method
    no_card_path = "/model/Project/#{Project.create(name: "NoCard").ubid}/charge_card"
    expect { visit no_card_path }.to raise_error(RuntimeError, "admin route not handled: #{no_card_path}")

    BillingRecord.create(
      project_id: p.id,
      resource_id: GithubRunner.generate_uuid,
      resource_name: "runner",
      span: Sequel::Postgres::PGRange.new(Time.now, Time.now + 1),
      billing_rate_id: BillingRate.from_resource_properties("GitHubRunnerMinutes", "standard-2", "global")["id"],
      amount: 11992,
    )
    intent_params = {currency: "usd", confirm: true, off_session: true, customer: "cus_123", payment_method: "pm_new"}

    # Rejects an amount below the minimum charge
    visit path
    fill_in "amount", with: "0.49"
    expect { click_button "Charge Card" }.to raise_error(CloverError, "Amount must be at least 0.5")

    # Shows a flash error when the charge does not succeed
    visit path
    fill_in "amount", with: "20"
    expect(payment_intents_service).to receive(:create).with({amount: 2000, **intent_params}).and_raise(Stripe::CardError.new("Your card was declined.", {}))
    click_button "Charge Card"
    expect(page).to have_flash_error("Charge failed: Your card was declined.")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"

    visit path
    fill_in "amount", with: "30"
    expect(payment_intents_service).to receive(:create).with({amount: 3000, **intent_params}).and_return(Stripe::PaymentIntent.construct_from(id: "pi_123", status: "processing"))
    click_button "Charge Card"
    expect(page).to have_flash_error("Payment intent pi_123 has status processing")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    expect(ResourceCredit.all).to eq []
    expect(p.reload.reputation).to eq "new"

    # Prefills the amount with the current usage
    visit "/model/Project/#{p.ubid}"
    click_link "Charge Card"
    expect(page).to have_field("amount", with: "12.49")
    expect(payment_intents_service).to receive(:create).with({amount: 1249, **intent_params}).and_return(Stripe::PaymentIntent.construct_from(id: "pi_456", status: "succeeded"))
    expect(Clog).to receive(:emit).with("Project card charged", {project_card_charged: {ubid: p.ubid, amount: 12.49, intent_id: "pi_456", admin: "admin"}}).and_call_original
    click_button "Charge Card"
    expect(page).to have_flash_notice("Charged card and added prepaid credit")
    expect(page.title).to eq "Ubicloud Admin - Project #{p.ubid}"
    credit = ResourceCredit.first
    expect(credit.project_id).to eq p.id
    expect(credit.name).to eq "Prepaid Credit"
    expect(credit.amount).to eq 12.49
    t = Time.now.utc
    expect(credit.active_from).to eq Time.utc(t.year, t.month)
    expect(p.reload.reputation).to eq "verified"

    # Charges a custom amount
    click_link "Charge Card"
    expect(page).to have_field("amount", with: "0.0")
    fill_in "amount", with: "19.99"
    expect(payment_intents_service).to receive(:create).with({amount: 1999, **intent_params}).and_return(Stripe::PaymentIntent.construct_from(id: "pi_789", status: "succeeded"))
    expect(Clog).to receive(:emit).with("Project card charged", {project_card_charged: {ubid: p.ubid, amount: 19.99, intent_id: "pi_789", admin: "admin"}}).and_call_original
    click_button "Charge Card"
    expect(page).to have_flash_notice("Charged card and added prepaid credit")
    expect(ResourceCredit.select_order_map(:amount)).to eq [12.49, 19.99]
  end

  it "lists multiple info pages with proper links and content in table format" do
    info_pages = [["first", "tag1", Time.now], ["second", "tag2", Time.now - 1], ["third", "tag3", Time.now - 2]].map do |summary, tag, created_at|
      Page.create(summary:, tag:, severity: "info", created_at:)
    end

    visit "/"
    expect(page).to have_table(class: "info-page-table")
    rows = page.all("table.info-page-table tbody tr")
    expect(rows.size).to eq(info_pages.size)

    rows.each_with_index do |row, index|
      cells = row.all("td")
      expect(cells.size).to eq(3) # Summary, Related Resources, Created At
      description_cell = cells[0]
      link = description_cell.find("a")
      info_page = info_pages[index]
      expect(link[:href]).to eq("/model/Page/#{info_page.ubid}")
      expect(link.text).to eq(info_page.summary)
      related_resources_cell = cells[1]
      expect(related_resources_cell).to have_content("No related resources")
      created_at_cell = cells[2]
      expect(created_at_cell).to have_content(/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/)
    end
  end

  it "does not render the info pages section when there are none" do
    visit "/"
    expect(page).to have_no_table(class: "info-page-table")
    expect(page).to have_no_css("h2", text: "Info Pages")
  end

  it "lists info pages with related resources as links in table format" do
    vm = create_vm
    info_page = Page.create(
      summary: "Test info page with related resources",
      tag: "tag1",
      details: {"related_resources" => [vm.ubid]},
      severity: "info",
    )

    visit "/"
    expect(page).to have_table(class: "info-page-table")
    rows = page.all("table.info-page-table tbody tr")
    expect(rows.size).to eq(1)

    row = rows.first
    cells = row.all("td")
    expect(cells.size).to eq(3) # Description, Related Resources, Created At
    summary_cell = cells[0]
    link = summary_cell.find("a")
    expect(link[:href]).to eq("/model/Page/#{info_page.ubid}")
    expect(link.text).to eq(info_page.summary)
    related_resources_cell = cells[1]
    expect(related_resources_cell).to have_link(vm.ubid, href: "/model/Vm/#{vm.ubid}")
    created_at_cell = cells[2]
    expect(created_at_cell).to have_content(/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/)
  end

  describe "rollouts" do
    before do
      project = Project.create(name: "Rollout-Project")
      allow(Config).to receive(:rollouts_project_id).and_return(project.id).at_least(:once)
      click_link "Manage Rollouts"
    end

    it "shows strand status" do
      expect(page.title).to eq "Ubicloud Admin - Manage Rollouts"
      expect(page).to have_content("No data available for Active Rollouts")

      rollouts_path = page.current_path
      strand = Prog::RolloutRhizome.assemble
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutRhizome", "start", "0", strand.ubid, "", "{}", "", "", ""]
      click_link strand.ubid
      expect(page.title).to eq "Ubicloud Admin - Strand #{strand.ubid}"

      strand.run
      visit rollouts_path
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutRhizome", "wait_initial_rhizome_install", "0", strand.ubid, "", "{}", "", "", ""]
    end

    it "allows creation of rhizome rollout strands" do
      click_button "Start Rhizome Rollout"

      st = Strand.first(prog: "RolloutRhizome")
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutRhizome", "start", "0", st.ubid, "admin", "{}", "", "", ""]
      expect(st.stack[0]["gap"]).to eq 30
      expect(st.stack[0]["auto_exit"]).to be true
    end

    it "allows creation of rhizome rollout strands with a custom gap" do
      fill_in "rhizome_gap", with: "5"
      click_button "Start Rhizome Rollout"

      st = Strand.first(prog: "RolloutRhizome")
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")
      expect(st.stack[0]["gap"]).to eq 5
    end

    it "allows creation of rhizome rollout strands with auto exit disabled" do
      uncheck "rhizome_auto_exit"
      click_button "Start Rhizome Rollout"

      st = Strand.first(prog: "RolloutRhizome")
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutRhizome", "start", "0", st.ubid, "admin", "{}", "", "", ""]
      expect(st.stack[0]["auto_exit"]).to be false
      expect(st.stack[0]["started_by"]).to eq "admin"
    end

    it "shows error for an invalid class/semaphore selection" do
      # The select only offers valid options, so submit a tampered request directly.
      csrf = find("#start-semaphore-rollout input[name=_csrf]", visible: :all).value
      page.driver.submit :post, "/rollouts/start/RolloutSemaphore", _csrf: csrf, class_semaphore: "Page bad", increment: "increment", gap: "60"

      expect(page).to have_flash_error("invalid semaphore for class")
      expect(Strand.first(prog: "RolloutSemaphore")).to be_nil
    end

    it "allows creation of semaphore increment rollout strands" do
      page_st = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil)

      select "Page - resolve", from: "Class - Semaphore"
      fill_in "Gap (seconds)", with: "90"
      click_button "Start Semaphore Rollout"

      st = Strand.first(prog: "RolloutSemaphore")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{}", "", "", "increment resolve"]
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      expect(st.stack[0]["semaphore"]).to eq "resolve"
      expect(st.stack[0]["remaining"]).to eq [page_st.id]
      expect(st.stack[0]["gap"]).to eq 90
      expect(st.stack[0]["increment"]).to be true
      expect(st.stack[0]["wait_label"]).to be true
      expect(st.stack[0]["auto_exit"]).to be true
      expect(st.stack[0]["started_by"]).to eq "admin"

      st.run
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "wait_current", "0", st.ubid, "admin", "{}", "", "", "increment resolve"]

      Semaphore.where(strand_id: page_st.id, name: "resolve").delete
      st.run
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{\"remaining\" => 0, \"completed\" => 1}", "", "", "increment resolve"]
    end

    it "allows creation of semaphore increment rollout strands with locations and wait labels and auto exit disabled" do
      fsn1_vm = create_vm
      hel1_vm = create_vm(location_id: Location::HETZNER_HEL1_ID)

      Strand.create_with_id(fsn1_vm, prog: "Vm::Metal::Nexus", label: "start")
      Strand.create_with_id(hel1_vm, prog: "Vm::Metal::Nexus", label: "start")

      select "Vm - update_firewall_rules", from: "Class - Semaphore"
      select "hetzner-fsn1"
      fill_in "Wait Label", with: "wait"
      uncheck "semaphore_auto_exit"
      click_button "Start Semaphore Rollout"

      st = Strand.first(prog: "RolloutSemaphore")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{}", "", "", "increment update_firewall_rules"]
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      expect(st.stack[0]["semaphore"]).to eq "update_firewall_rules"
      expect(st.stack[0]["remaining"]).to eq [fsn1_vm.id]
      expect(st.stack[0]["gap"]).to eq 60
      expect(st.stack[0]["increment"]).to be true
      expect(st.stack[0]["wait_label"]).to eq "wait"
      expect(st.stack[0]["auto_exit"]).to be false
    end

    it "allows creation of semaphore increment without wait rollout strands" do
      page_st = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil)

      select "Page - resolve", from: "Class - Semaphore"
      choose "Increment Without Waiting"
      click_button "Start Semaphore Rollout"

      st = Strand.first(prog: "RolloutSemaphore")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{}", "", "", "increment resolve"]
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      expect(st.stack[0]["semaphore"]).to eq "resolve"
      expect(st.stack[0]["remaining"]).to eq [page_st.id]
      expect(st.stack[0]["gap"]).to eq 60
      expect(st.stack[0]["increment"]).to be true
      expect(st.stack[0]["wait_label"]).to be false
      expect(st.stack[0]["auto_exit"]).to be true

      st.run
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{\"remaining\" => 0, \"completed\" => 1}", "", "", "increment resolve"]
    end

    it "allows creation of semaphore decrement rollout strands" do
      page_st = Prog::PageNexus.assemble("some problem", %w[a].freeze, nil, resource_id: nil)

      select "Page - resolve", from: "Class - Semaphore"
      fill_in "Gap (seconds)", with: "90"
      choose "Decrement"
      click_button "Start Semaphore Rollout"

      st = Strand.first(prog: "RolloutSemaphore")
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{}", "", "", "decrement resolve"]
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      expect(st.stack[0]["semaphore"]).to eq "resolve"
      expect(st.stack[0]["remaining"]).to eq [page_st.id]
      expect(st.stack[0]["gap"]).to eq 90
      expect(st.stack[0]["increment"]).to be false
      expect(st.stack[0]["auto_exit"]).to be true

      st.run
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSemaphore", "start", "0", st.ubid, "admin", "{\"remaining\" => 0, \"completed\" => 1}", "", "", "decrement resolve"]
    end

    it "allows pausing and unpausing strands" do
      rollouts_path = page.current_path
      click_button "Start Rhizome Rollout"

      click_button "Pause"
      st = Strand.first(prog: "RolloutRhizome")
      expect(page).to have_flash_notice("Strand #{st.ubid} paused")
      expect(st.semaphores.map(&:name)).to eq ["pause"]

      st.this.update(schedule: "2100-01-01")
      click_button "Unpause"
      expect(page).to have_flash_notice("Strand #{st.ubid} unpaused")
      expect(st.semaphores(reload: true)).to eq []
      expect(st.this.get(:schedule)).to be_within(10).of(Time.now)

      visit rollouts_path
      st.destroy
      click_button "Pause"
      expect(page).to have_flash_error("Strand not found, it was probably already deleted")
    end

    it "shows patch rollout strands and allows pausing them" do
      vm_host = create_vm_host(os_version: "ubuntu-24.04")
      version = Prog::Vm::HostNexus::CUSTOM_KERNELS.keys.first.last
      st = Prog::RolloutPatch.assemble(vm_host_ids: [vm_host.id], concurrency: 2, custom_kernel_version: version, started_by: "admin")
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutPatch", "wait", "0", st.ubid, "admin", "{\"remaining\" => 1, \"in_progress\" => 0, \"completed\" => 0, \"failed\" => 0, \"custom_kernel_version\" => \"#{version}\"}", "", "", ""]

      click_button "Pause"
      expect(page).to have_flash_notice("Strand #{st.ubid} paused")
      expect(st.semaphores.map(&:name)).to eq ["pause"]
    end

    it "shows sshd config rollout strands and allows destroying them" do
      sshable = Sshable.create(host: "192.168.1.100")
      st = Prog::RolloutSshdConfig.assemble(target_folder: "host", sshable_ids: [sshable.id], concurrency: 1, started_by: "admin")
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSshdConfig", "wait", "0", st.ubid, "admin", "{}", "", "", ""]

      click_button "Destroy"
      expect(page).to have_flash_notice("Strand #{st.ubid} destroyed")
      expect(st.semaphores.map(&:name)).to eq ["destroy"]
    end

    it "shows ssh key rotation rollout strands and allows pausing them" do
      sshable = Sshable.create(host: "192.168.1.100")
      st = Prog::RolloutSshKeyRotation.assemble(sshable_ids: [sshable.id], concurrency: 1, started_by: "admin")
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSshKeyRotation", "wait", "0", st.ubid, "admin", "{}", "", "", ""]

      click_button "Pause"
      expect(page).to have_flash_notice("Strand #{st.ubid} paused")
      expect(st.semaphores.map(&:name)).to eq ["pause"]
    end

    it "shows systemd unit dir repair rollout strands and allows pausing them" do
      vm_host = create_vm_host(location_id: Location::GITHUB_RUNNERS_ID)
      st = Prog::RolloutSystemdUnitDirRepair.assemble(vm_host_ids: [vm_host.id], concurrency: 1, started_by: "admin")
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutSystemdUnitDirRepair", "wait", "0", st.ubid, "admin", "{\"remaining\" => 1, \"in_progress\" => 0, \"repaired\" => 0, \"skipped\" => 0, \"failed\" => 0}", "", "", ""]

      click_button "Pause"
      expect(page).to have_flash_notice("Strand #{st.ubid} paused")
      expect(st.semaphores.map(&:name)).to eq ["pause"]
    end

    it "allows destroying strands" do
      click_button "Start Rhizome Rollout"

      click_button "Destroy"
      st = Strand.first(prog: "RolloutRhizome")
      expect(page).to have_flash_notice("Strand #{st.ubid} destroyed")
      expect(st.semaphores.map(&:name)).to eq ["destroy"]
    end

    it "allows marking RolloutRhizome strands as having working GitHub Runners" do
      click_button "Start Rhizome Rollout"

      st = Strand.first(prog: "RolloutRhizome")
      st.stack[0]["monitor_github_runners_until"] = Time.now.to_i
      st.modified!(:stack)
      st.save_changes
      page.refresh

      click_button "Github Runners Work"
      expect(page).to have_flash_notice("Strand #{st.ubid} updated")
      expect(st.semaphores.map(&:name)).to eq ["github_runners_work"]
    end

    def create_minio_vm_host(**args)
      vm_host = create_vm_host(**args)
      cluster = MinioCluster.create(
        location_id: Location::HETZNER_FSN1_ID,
        name: "minio-cluster-name",
        admin_user: "minio-admin",
        admin_password: "dummy-password",
        root_cert_1: "dummy-root-cert-1",
        root_cert_2: "dummy-root-cert-2",
        project_id: Project.create(name: "minio-project").id,
      )
      pool = MinioPool.create(
        cluster_id: cluster.id,
        start_index: 0,
        server_count: 1,
        drive_count: 1,
        storage_size_gib: 100,
        vm_size: "standard-2",
      )
      MinioServer.create(
        minio_pool_id: pool.id,
        vm_id: create_vm(vm_host_id: vm_host.id).id,
        index: 0,
      )
      vm_host
    end

    it "allows creation of boot image rollout strands" do
      vm_host = create_vm_host
      create_minio_vm_host
      version = Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("ubuntu-noble", "x64").keys.max

      select "ubuntu-noble", from: "Image Name"
      fill_in "Version", with: version
      check "hetzner-fsn1"
      click_button "Start Boot Image Rollout"

      st = Strand.first(prog: "RolloutBootImage")
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      frame = st.stack[0]
      expect(frame["image_name"]).to eq "ubuntu-noble"
      expect(frame["version"]).to eq version
      expect(frame["arch"]).to eq "x64"
      expect(frame["concurrency"]).to eq 10
      expect(frame["pause_stages"]).to be false
      expect(frame["todo"]).to eq [vm_host.id]
      expect(frame["started_by"]).to eq "admin"
    end

    it "allows creation of boot image rollout strands with custom options" do
      vm_host1 = create_vm_host(arch: "arm64", created_at: Time.utc(2024, 1, 1))
      vm_host2 = create_vm_host(arch: "arm64", created_at: Time.utc(2024, 1, 2))
      minio_host = create_minio_vm_host(arch: "arm64", created_at: Time.utc(2024, 1, 3))
      create_vm_host(arch: "arm64", location_id: Location::GITHUB_RUNNERS_ID)
      version = Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("ubuntu-noble", "arm64").keys.max

      select "ubuntu-noble", from: "Image Name"
      fill_in "Version", with: version
      select "arm64", from: "Arch"
      fill_in "Concurrency", with: "3"
      uncheck "Exclude Minio Hosts"
      check "Pause Between Stages"
      fill_in "Exclude VM Host IDs (comma separated)", with: " #{vm_host1.ubid}, #{vm_host2.id},, "
      check "hetzner-fsn1"
      click_button "Start Boot Image Rollout"

      st = Strand.first(prog: "RolloutBootImage")
      expect(page).to have_flash_notice("Started rollout strand: #{st.ubid}")

      frame = st.stack[0]
      expect(frame["arch"]).to eq "arm64"
      expect(frame["concurrency"]).to eq 3
      expect(frame["pause_stages"]).to be true
      expect(frame["todo"]).to eq [minio_host.id]
    end

    it "shows error when starting boot image rollout with invalid version" do
      select "ubuntu-noble", from: "Image Name"
      fill_in "Version", with: "20990101"
      check "hetzner-fsn1"
      click_button "Start Boot Image Rollout"

      expect(page).to have_flash_error("invalid version for boot image")
      expect(Strand.first(prog: "RolloutBootImage")).to be_nil
    end

    it "shows error when starting boot image rollout with invalid excluded vm host id" do
      version = Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("ubuntu-noble", "x64").keys.max

      select "ubuntu-noble", from: "Image Name"
      fill_in "Version", with: version
      fill_in "Exclude VM Host IDs (comma separated)", with: "not-an-id"
      check "hetzner-fsn1"
      click_button "Start Boot Image Rollout"

      expect(page).to have_flash_error("invalid vm host id: not-an-id")
      expect(Strand.first(prog: "RolloutBootImage")).to be_nil
    end

    it "allows rolling back boot image rollout strands and shows their status" do
      vm_host = create_vm_host
      version = Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("ubuntu-noble", "x64").keys.max
      st = Prog::RolloutBootImage.assemble(image_name: "ubuntu-noble", version:, concurrency: 10)
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutBootImage", "wait", "0", st.ubid, "", "{\"image\" => \"ubuntu-noble #{version} x64\"}", "", "", ""]

      frame = st.stack[0]
      frame["todo"] = []
      frame["in_progress"] = []
      frame["stages"] = [[vm_host.id]]
      frame["completed"] = [vm_host.id]
      st.modified!(:stack)
      st.save_changes
      page.refresh
      expect(page.all(".rollouts-table td").map(&:text)).to eq ["RolloutBootImage", "wait", "0", st.ubid, "", "{\"remaining\" => 1, \"completed\" => 1, \"image\" => \"ubuntu-noble #{version} x64\"}", "", "", ""]

      click_button "Rollback"
      expect(page).to have_flash_notice("Strand #{st.ubid} updated")
      expect(st.semaphores.map(&:name)).to eq ["rollback"]
    end
  end

  describe "kubernetes node image" do
    before do
      kubernetes_project = Project.create(name: "Kubernetes-Service")
      image_project = Project.create(name: "Machine-Images-Service")
      allow(Config).to receive_messages(kubernetes_service_project_id: kubernetes_project.id, machine_images_service_project_id: image_project.id)
      MachineImageStore.create(project_id: image_project.id, location_id: Option.kubernetes_locations.first.id, provider: "r2", region: "auto", endpoint: "https://r2.cloudflare.com/", bucket: "test-bucket", access_key: "ak", secret_key: "sk")
      click_link "Build Kubernetes Node Image"
    end

    it "starts a build and lists it" do
      kubernetes_version = Option.kubernetes_versions.first
      location = Option.kubernetes_locations.first

      expect(page.title).to eq "Ubicloud Admin - Build Kubernetes Node Image"
      expect(page).to have_content("No data available for Active Node Image Builds")

      select kubernetes_version, from: "Kubernetes Version"
      select location.display_name, from: "Location"
      fill_in "Image Version", with: "20260730.1.0"
      click_button "Start Node Image Build"

      st = Strand.first(prog: "Kubernetes::BuildNodeImage")
      expect(page).to have_flash_notice("Started kubernetes node image build strand: #{st.ubid}")
      expect(st.stack.first.values_at("kubernetes_version", "location_id", "image_version"))
        .to eq [kubernetes_version, location.id, "20260730.1.0"]
      expect(page.all(".kubernetes-node-image-table td").map(&:text))
        .to eq ["wait_vm", "0", st.ubid, kubernetes_version, location.display_name, "20260730.1.0", ""]
    end

    it "destroys a build" do
      st = Prog::Kubernetes::BuildNodeImage.assemble(kubernetes_version: Option.kubernetes_versions.first, location_id: Option.kubernetes_locations.first.id, image_version: "20260730.1.0")
      page.refresh

      click_button "Destroy"

      expect(page).to have_flash_notice("Destroying node image build strand: #{st.ubid}")
      expect(st.semaphores.map(&:name)).to eq ["destroy"]
    end

    it "shows error when destroying a build that is already gone" do
      st = Prog::Kubernetes::BuildNodeImage.assemble(kubernetes_version: Option.kubernetes_versions.first, location_id: Option.kubernetes_locations.first.id, image_version: "20260730.1.0")
      page.refresh
      st.destroy

      click_button "Destroy"

      expect(page).to have_flash_error("Strand not found, it was probably already deleted")
    end

    it "shows error for an unsupported kubernetes version" do
      # The select only offers valid options, so submit a tampered request directly.
      csrf = find("#start-kubernetes-node-image input[name=_csrf]", visible: :all).value
      page.driver.submit :post, "/kubernetes-node-image", _csrf: csrf,
        kubernetes_version: "v0.1", location_id: Option.kubernetes_locations.first.ubid, image_version: "20260730.1.0"

      expect(page).to have_flash_error("invalid kubernetes version")
      expect(Strand.first(prog: "Kubernetes::BuildNodeImage")).to be_nil
    end

    it "shows error for a location without kubernetes" do
      csrf = find("#start-kubernetes-node-image input[name=_csrf]", visible: :all).value
      page.driver.submit :post, "/kubernetes-node-image", _csrf: csrf,
        kubernetes_version: Option.kubernetes_versions.first, location_id: Location[Location::HETZNER_HEL1_ID].ubid, image_version: "20260730.1.0"

      expect(page).to have_flash_error("invalid location for kubernetes")
      expect(Strand.first(prog: "Kubernetes::BuildNodeImage")).to be_nil
    end

    it "shows error for an invalid image version" do
      select Option.kubernetes_versions.first, from: "Kubernetes Version"
      select Option.kubernetes_locations.first.display_name, from: "Location"
      fill_in "Image Version", with: "not a version"
      click_button "Start Node Image Build"

      expect(page).to have_flash_error("invalid image version")
      expect(Strand.first(prog: "Kubernetes::BuildNodeImage")).to be_nil
    end

    it "shows error for an image version that already exists" do
      kubernetes_version = Option.kubernetes_versions.first
      location = Option.kubernetes_locations.first
      name = "kubernetes-#{kubernetes_version.tr(".", "_")}"
      machine_image = MachineImage.create(project_id: Config.machine_images_service_project_id, location_id: location.id, name:, arch: "x64")
      MachineImageVersion.create(machine_image_id: machine_image.id, version: "20260730.1.0")

      select kubernetes_version, from: "Kubernetes Version"
      select location.display_name, from: "Location"
      fill_in "Image Version", with: "20260730.1.0"
      click_button "Start Node Image Build"

      expect(page).to have_flash_error("image version 20260730.1.0 already exists for #{name}")
      expect(Strand.first(prog: "Kubernetes::BuildNodeImage")).to be_nil
    end
  end

  describe "remove boot images" do
    before do
      click_link "Remove Boot Images"
    end

    it "lists boot image groups and removes only unused images" do
      expect(page.title).to eq "Ubicloud Admin - Remove Boot Images"
      expect(page).to have_content("No data available for Boot Images")

      remove_path = page.current_path
      vmh1 = create_vm_host
      vmh2 = create_vm_host
      used = BootImage.create(name: "ubuntu-noble", version: "20240101", vm_host_id: vmh1.id, size_gib: 14, activated_at: Time.now)
      unused = BootImage.create(name: "ubuntu-noble", version: "20240101", vm_host_id: vmh2.id, size_gib: 14, activated_at: Time.now)
      vm = create_vm(vm_host_id: vmh1.id)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 5, disk_index: 0, boot_image_id: used.id)

      visit remove_path
      expect(page.all(".boot-images-table td").map(&:text)).to eq ["ubuntu-noble", "20240101", "2", "1", "Remove"]

      click_link "Remove"
      expect(page).to have_content("schedule removal of 1 of 2 image(s)")

      click_button "Confirm Remove"
      expect(page).to have_flash_notice("Scheduled removal of 1 boot image(s) for ubuntu-noble 20240101")
      expect(Strand.where(prog: "RemoveBootImage").map { it.stack.first["subject_id"] }).to eq [unused.id]
    end

    it "shows a message and no button when there are no removable images" do
      vmh = create_vm_host
      image = BootImage.create(name: "ubuntu-noble", version: "20240101", vm_host_id: vmh.id, size_gib: 14, activated_at: Time.now)
      vm = create_vm(vm_host_id: vmh.id)
      VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 5, disk_index: 0, boot_image_id: image.id)

      page.refresh
      click_link "Remove"
      expect(page).to have_content("There are no images to remove.")
      expect(page).to have_no_button("Confirm Remove")
    end
  end

  describe "local E2E" do
    before do
      project = Project.create(name: "Postgres-Service-Project")
      allow(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
      allow(Config).to receive(:local_e2e_postgres_test_project_id).and_return(nil).at_least(:once)
      click_link "Manage Local E2E"
    end

    it "shows strand status" do
      expect(page.title).to eq "Ubicloud Admin - Manage Local E2E"
      expect(page).to have_content("No data available for Active Local E2E Strands")

      local_e2e_path = page.current_path
      strand = Prog::Test::PostgresResource.assemble(provider: "metal")
      page.refresh
      expect(page.all(".local-e2e-table td").map(&:text)).to eq ["Test::PostgresResource", "start", "0", strand.ubid, '{"provider" => "metal"}', "", ""]
      click_link strand.ubid
      expect(page.title).to eq "Ubicloud Admin - Strand #{strand.ubid}"

      strand.run
      pg_ubid = UBID.to_ubid(strand.stack[0]["postgres_resource_id"])
      visit local_e2e_path
      expect(page.all(".local-e2e-table td").map(&:text)).to eq ["Test::PostgresResource", "wait_postgres_resource", "0", strand.ubid, "{\"provider\" => \"metal\", \"postgres_resource\" => \"#{pg_ubid}\"}", "", ""]
      click_link pg_ubid
      expect(page.title).to eq "Ubicloud Admin - PostgresResource #{pg_ubid}"
    end

    it "allows creation of strands" do
      local_e2e_path = page.current_path
      expect { click_button "Start Local E2E Strand" }.to raise_error(RuntimeError)

      visit local_e2e_path
      select "metal"
      expect { click_button "Start Local E2E Strand" }.to raise_error(Roda::RodaPlugins::TypecastParams::Error)

      visit local_e2e_path
      check "PostgresResource"
      expect { click_button "Start Local E2E Strand" }.to raise_error(RuntimeError)

      visit local_e2e_path
      check "PostgresResource"
      select "metal"
      click_button "Start Local E2E Strand"

      st = Strand.first(prog: "Test::PostgresResource")
      expect(st.stack[0]["local_e2e"]).to be true
      expect(page).to have_flash_notice("Started local E2E strand(s): #{st.ubid}")
      expect(page.all(".local-e2e-table td").map(&:text)).to eq ["Test::PostgresResource", "start", "0", st.ubid, '{"provider" => "metal"}', "", ""]
    end

    it "allows creation of multiple strands" do
      check "PostgresResource"
      check "HaPostgresResource"
      select "metal"
      click_button "Start Local E2E Strand"

      ha_pg_st = Strand.first(prog: "Test::HaPostgresResource")
      pg_st = Strand.first(prog: "Test::PostgresResource")
      expect(page).to have_flash_notice("Started local E2E strand(s): #{pg_st.ubid} #{ha_pg_st.ubid}")
      expect(page.all(".local-e2e-table td").map(&:text)).to eq [
        "Test::HaPostgresResource", "start", "0", ha_pg_st.ubid, '{"provider" => "metal"}', "", "",
        "Test::PostgresResource", "start", "0", pg_st.ubid, '{"provider" => "metal"}', "", "",
      ]
    end

    it "allows creation of loop strands" do
      check "PostgresResource"
      check "HaPostgresResource"
      select "metal"
      check "Loop?"
      click_button "Start Local E2E Strand"

      st = Strand.first(prog: "Test::LocalE2eLoop")
      expect(page).to have_flash_notice("Started local E2E strand(s): #{st.ubid}")
      expect(page.all(".local-e2e-table td").map(&:text)).to eq ["Test::LocalE2eLoop", "start", "0", st.ubid, "{\"progs\" => [\"PostgresResource\", \"HaPostgresResource\"], \"prog_args\" => {\"provider\" => \"metal\"}, \"starts\" => 0, \"successes\" => 0, \"failures\" => 0}", "", ""]

      st.run
      page.refresh
      child_ubid = st.children[0].ubid
      expect(page.all(".local-e2e-table td").map(&:text)).to eq [
        "Test::LocalE2eLoop", "wait", "0", st.ubid, "{\"progs\" => [\"HaPostgresResource\", \"PostgresResource\"], \"prog_args\" => {\"provider\" => \"metal\"}, \"starts\" => 1, \"successes\" => 0, \"failures\" => 0, \"current_strand\" => \"#{child_ubid}\"}", "", "",
        "Test::PostgresResource", "start", "0", child_ubid, "{\"provider\" => \"metal\"}", "", "",
      ]
    end

    it "allows pausing and unpausing strands" do
      local_e2e_path = page.current_path
      check "PostgresResource"
      select "metal"
      click_button "Start Local E2E Strand"

      click_button "Pause"
      st = Strand.first(prog: "Test::PostgresResource")
      expect(page).to have_flash_notice("Strand #{st.ubid} paused")
      expect(st.semaphores.map(&:name)).to eq ["pause"]

      st.this.update(schedule: "2100-01-01")
      click_button "Unpause"
      expect(page).to have_flash_notice("Strand #{st.ubid} unpaused")
      expect(st.semaphores(reload: true)).to eq []
      expect(st.this.get(:schedule)).to be_within(10).of(Time.now)

      st.this.update(prog: "Test::Base")
      expect { click_button "Pause" }.to raise_error(RuntimeError)

      visit local_e2e_path
      st.destroy
      click_button "Pause"
      expect(page).to have_flash_error("Strand not found, it was probably already deleted")
    end

    it "allows destroying strands" do
      check "PostgresResource"
      select "metal"
      click_button "Start Local E2E Strand"

      click_button "Destroy"
      st = Strand.first(prog: "Test::PostgresResource")
      expect(page).to have_flash_notice("Strand #{st.ubid} destroyed")
      expect(st.semaphores.map(&:name)).to eq ["destroy"]
    end

    it "allows destroying loop strand" do
      check "PostgresResource"
      select "metal"
      check "Loop?"
      click_button "Start Local E2E Strand"

      click_button "Destroy"
      st = Strand.first(prog: "Test::LocalE2eLoop")
      expect(page).to have_flash_notice("Strand #{st.ubid} destroyed")
      expect(st.semaphores.map(&:name)).to eq ["destroy"]
    end
  end

  describe "setup-vm-host" do
    before do
      click_link "Setup VM Hosts"
    end

    def stub_hetzner_rename(*server_identifiers)
      server_identifiers.each do |server_identifier|
        stub_request(:post, "https://robot-ws.your-server.de/server/#{server_identifier}").to_return(status: 200, body: "{}")
      end
    end

    it "shows unprepared hosts" do
      expect(page.title).to eq "Ubicloud Admin - Setup VM Hosts"
      expect(page).to have_content("No data available for Unprepared VM Hosts")

      location_options = find_by_id("location_id").all("option").map(&:text)
      expect(location_options).to include("hetzner-fsn1", "leaseweb-wdc02")
      expect(location_options).not_to include("us-east-1")
      expect(find_by_id("provider_name").all("option").map(&:text)).to eq ["", "hetzner", "leaseweb", "leaseweb-eu", "bacloud", "servernet"]
      expect(find_by_id("custom_kernel_version").all("option").map(&:text)).to eq ["", "6.8.0-151.151+ubi1"]
      expect(page).to have_select("Location", selected: "github-runners")
      expect(page).to have_select("Provider", selected: "hetzner")

      create_vm_host
      st = Prog::Vm::HostNexus.assemble("127.0.0.1")
      vmh = VmHost[st.id]
      vmh.update(total_cores: 48, total_hugepages_1g: 316)
      StorageDevice.create(name: "nvme0", total_storage_gib: 100, available_storage_gib: 50, vm_host_id: vmh.id)

      page.refresh
      expect(page.all(".unprepared-vm-hosts-table td").map(&:text)).to eq [
        vmh.ubid, "127.0.0.1", "", "", "start", "127.0.0.1/32", "100", "316", "48",
      ]
      click_link vmh.ubid
      expect(page.title).to eq "Ubicloud Admin - VmHost #{vmh.ubid}"
    end

    it "allows setting up a vm host" do
      stub_hetzner_rename("12345")

      fill_in "Hosts", with: "12345,1.2.3.4"
      select "hetzner-fsn1", from: "Location"
      select "hetzner", from: "Provider"
      check "ubuntu-jammy"
      check "github-ubuntu-2404"
      select "6.8.0-151.151+ubi1", from: "Custom Kernel"
      expect(page).to have_checked_field("Install OS")
      click_button "Setup VM Hosts"

      st = Strand.first(prog: "Vm::HostNexus")
      vmh = VmHost[st.id]
      expect(page).to have_flash_notice("VM host setup started: #{st.ubid} (hetzner 12345)")
      expect(vmh.sshable.host).to eq "1.2.3.4"
      expect(vmh.location_id).to eq Location::HETZNER_FSN1_ID
      expect(vmh.family).to eq "standard"
      expect(vmh.provider_name).to eq "hetzner"
      expect(vmh.provider.server_identifier).to eq "12345"

      frame = st.stack.first
      expect(frame["vhost_block_backend_version"]).to eq Config.vhost_block_backend_version
      expect(frame["default_boot_images"]).to contain_exactly("ubuntu-jammy", "github-ubuntu-2404")
      expect(frame["install_os"]).to be true
      expect(frame["custom_kernel_version"]).to eq "6.8.0-151.151+ubi1"

      expect(page.all(".unprepared-vm-hosts-table td").map(&:text)).to eq [
        vmh.ubid, "1.2.3.4", "hetzner", "12345", "start", "", "", "0", "",
      ]
    end

    it "allows setting up a vm host without boot images or OS install" do
      stub_hetzner_rename("54321")

      fill_in "Hosts", with: "54321,1.2.3.5"
      select "hetzner-fsn1", from: "Location"
      select "premium", from: "Family"
      select "hetzner", from: "Provider"
      fill_in "Vhost Block Backend Version", with: "v0.2.2"
      uncheck "Install OS"
      click_button "Setup VM Hosts"

      st = Strand.first(prog: "Vm::HostNexus")
      expect(page).to have_flash_notice("VM host setup started: #{st.ubid} (hetzner 54321)")
      expect(VmHost[st.id].family).to eq "premium"

      expect(st.stack.first).to eq("vhost_block_backend_version" => "v0.2.2", "default_boot_images" => [], "install_os" => false)
    end

    it "allows setting up multiple vm hosts" do
      stub_hetzner_rename("12345", "54321")

      fill_in "Hosts", with: "12345,1.2.3.4\n\n 54321 , 1.2.3.5 \n"
      click_button "Setup VM Hosts"

      vmh1 = VmHost.first(sshable: Sshable.where(host: "1.2.3.4"))
      vmh2 = VmHost.first(sshable: Sshable.where(host: "1.2.3.5"))
      expect(page).to have_flash_notice("VM host setup started: #{vmh1.ubid} (hetzner 12345), #{vmh2.ubid} (hetzner 54321)")
      expect(vmh1.provider.server_identifier).to eq "12345"
      expect(vmh2.provider.server_identifier).to eq "54321"
      expect([vmh1.location_id, vmh2.location_id]).to eq [Location::GITHUB_RUNNERS_ID] * 2
    end

    it "allows setting up bacloud vm hosts with ipv4 subnet and net6" do
      fill_in "Hosts", with: "12345,1.2.3.4,5.6.7.8/28,2a01:4f8:10a::/64\n54321,1.2.3.5,5.6.8.0/30"
      select "premium", from: "Family"
      select "bacloud", from: "Provider"
      click_button "Setup VM Hosts"

      vmh1 = VmHost.first(sshable: Sshable.where(host: "1.2.3.4"))
      vmh2 = VmHost.first(sshable: Sshable.where(host: "1.2.3.5"))
      expect(page).to have_flash_notice("VM host setup started: #{vmh1.ubid} (bacloud 12345), #{vmh2.ubid} (bacloud 54321)")
      expect(vmh1.provider_name).to eq "bacloud"
      expect(vmh1.provider.server_identifier).to eq "12345"
      expect(vmh1.assigned_subnets.map { it.cidr.to_s }).to contain_exactly("1.2.3.4/32", "5.6.7.0/28")
      expect(vmh1.net6.to_s).to eq "2a01:4f8:10a::/64"
      expect(vmh2.assigned_subnets.map { it.cidr.to_s }).to contain_exactly("1.2.3.5/32", "5.6.8.0/30")
      expect(vmh2.net6).to be_nil
      expect([vmh1.ipv6_disabled, vmh2.ipv6_disabled]).to eq [false, false]
    end

    it "allows setting up servernet vm hosts with ipv6 disabled" do
      fill_in "Hosts", with: "12345,1.2.3.4,5.6.7.0/28"
      select "servernet", from: "Provider"
      check "IPv6 Disabled"
      click_button "Setup VM Hosts"

      st = Strand.first(prog: "Vm::HostNexus")
      vmh = VmHost[st.id]
      expect(page).to have_flash_notice("VM host setup started: #{st.ubid} (servernet 12345)")
      expect(vmh.provider_name).to eq "servernet"
      expect(vmh.ipv6_disabled).to be true
      expect(vmh.net6).to be_nil
      expect(vmh.assigned_subnets.map { it.cidr.to_s }).to contain_exactly("1.2.3.4/32", "5.6.7.0/28")
    end

    it "raises error for an invalid ipv4 subnet or net6" do
      {
        "12345,1.2.3.4,2a01::/64" => "invalid IPv4 subnet: 2a01::/64",
        "12345,1.2.3.4,not-a-subnet" => "invalid IPv4 subnet: not-a-subnet",
        "12345,1.2.3.4,5.6.7.0/28,5.6.8.0/28" => "invalid IPv6 subnet: 5.6.8.0/28",
      }.each do |line, message|
        visit "/setup-vm-host"
        fill_in "Hosts", with: line
        select "bacloud", from: "Provider"
        expect { click_button "Setup VM Hosts" }.to raise_error(CloverError, message)
      end
      expect(VmHost.count).to eq 0
    end

    it "raises error for an address that is not IPv4" do
      %w[not-an-ip 2a01::1].each do |host|
        visit "/setup-vm-host"
        fill_in "Hosts", with: "12345,#{host}"
        select "hetzner-fsn1", from: "Location"
        select "hetzner", from: "Provider"
        expect { click_button "Setup VM Hosts" }.to raise_error(CloverError, "invalid IPv4 address: #{host}")
      end
      expect(VmHost.count).to eq 0
    end

    it "raises error for a malformed host line" do
      ["1.2.3.4", ",1.2.3.4", "12345,1.2.3.4,5.6.7.0/28,2a01::/64,extra"].each do |line|
        visit "/setup-vm-host"
        fill_in "Hosts", with: "12345,1.2.3.5\n#{line}"
        select "hetzner-fsn1", from: "Location"
        select "hetzner", from: "Provider"
        expect { click_button "Setup VM Hosts" }.to raise_error(CloverError, "invalid host line: #{line}")
      end
      expect(VmHost.count).to eq 0
    end
  end

  it "shows admin list" do
    click_link "View Admin List"
    expect(page.title).to eq "Ubicloud Admin - Admin List"
    expect(page.all("#admin-list li").map(&:text)).to eq ["admin"]
    DB[:admin_account].insert(login: "foo")
    page.refresh
    expect(page.all("#admin-list li").map(&:text)).to eq ["admin", "foo"]
  end

  it "shows GitHub runner x64 VM usage" do
    project = Project.create(name: "test-project")
    project.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpu"]["id"], value: 400)
    project.set_ff_spill_to_alien_runners(true)
    installation = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: project.id)
    installation_id = installation.id
    repository_name = "test-repo"
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud", allocated_at: Time.now)
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud-arm")
    vm2 = create_vm(vcpus: 2, allocated_at: Time.now)
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud-standard-2", allocated_at: Time.now, vm_id: vm2.id, location_id: vm2.location_id)
    vm4 = create_vm(vcpus: 4, family: "premium")
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud-standard-4", allocated_at: Time.now, vm_id: vm4.id, location_id: vm4.location_id)
    vm8 = create_vm(vcpus: 8, family: "m7a")
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud-standard-8", allocated_at: Time.now, vm_id: vm8.id, location_id: vm8.location_id)
    vm30 = create_vm(vcpus: 32, family: "m7a", allocated_at: Time.now)
    GithubRunner.create(installation_id:, repository_name:, label: "ubicloud-standard-30", allocated_at: Time.now, vm_id: vm30.id, location_id: Location::HETZNER_HEL1_ID)
    expect(Config).to receive(:github_runner_aws_location_id).and_return(Location::HETZNER_HEL1_ID)
    create_vm_host(location_id: Location::GITHUB_RUNNERS_ID, family: "standard", used_cores: 12, total_cores: 48)
    create_vm_host(location_id: Location::GITHUB_RUNNERS_ID, family: "premium", used_cores: 12, total_cores: 24)
    create_vm_host(location_id: Location::HETZNER_FSN1_ID, family: "standard", used_cores: 48, total_cores: 48)
    service_project = Project.create(name: "runner-service")
    aws_location = Location.create(name: "eu-central-1", provider: "aws", project_id: service_project.id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
    allow(Config).to receive_messages(github_runner_service_project_id: service_project.id, github_runner_aws_location_id: aws_location.id)
    create_vm(project_id: service_project.id, location_id: aws_location.id, name: "aws-vm-1", vcpus: 4)
    create_vm(project_id: service_project.id, location_id: aws_location.id, name: "aws-vm-2", vcpus: 8)
    create_vm(project_id: service_project.id, location_id: aws_location.id, name: "aws-vm-3", arch: "arm64", vcpus: 16)
    installation.add_private_subnet(PrivateSubnet.create(name: "aws-ps", project_id: project.id, location_id: aws_location.id, net4: "10.0.0.0/26", net6: "fd10::/64"))
    installation.add_private_subnet(PrivateSubnet.create(name: "metal-ps", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, net4: "10.0.1.0/26", net6: "fd11::/64"))

    click_link "GitHub Runner VM Usage"
    expect(page.title).to eq "Ubicloud Admin - GitHub Runner x64 VM Usage"
    expect(page).to have_link "Show arm64"
    expect(page).to have_css("p", exact_text: "standard: vcpu 25.0%, hugepage 4.27% - premium: vcpu 50.0%, hugepage 4.27% - aws: vcpus 12, runners 2, VPCs 1 - gcp: vcpus 0, runners 0")
    expect(page).to have_css(".github-runner-usage details#github-runner-usage-family-sizes:not([open]) summary", text: "Show sizes")
    expect(page.all("#content td").map(&:text)).to eq [
      "TOTAL", "", "400",
      "2", "1", "1", "0", "1", "0",
      "46 / 46", "34 / 46", "30 / 128",
      "1", "0", "0", "0", "0", "0",
      "0", "1", "0", "0", "0",
      "0", "0", "1", "0", "1",
      "0", "0", "0",
      "test-installation", "premium", "400",
      "2", "1", "1", "0", "1", "0",
      "46 / 46", "34 / 46", "30 / 128",
      "1", "0", "0", "0", "0", "0",
      "0", "1", "0", "0", "0",
      "0", "0", "1", "0", "1",
      "0", "0", "0",
    ]

    click_link "test-installation"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{installation.ubid}"
  end

  it "shows GitHub runners on GCP in the x64 VM usage" do
    gcp_location = Location.create(name: "gcp-europe-west3", provider: "gcp", display_name: "gcp-europe-west3", ui_name: "GCP Frankfurt", visible: false)
    expect(Config).to receive(:github_runner_gcp_location_id).and_return(gcp_location.id)
    project = Project.create(name: "test-project")
    installation = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: project.id)
    vm = create_vm(vcpus: 32, family: "n4d-standard", location_id: gcp_location.id, allocated_at: Time.now)
    GithubRunner.create(installation_id: installation.id, repository_name: "test-repo", label: "ubicloud-premium-30", allocated_at: Time.now, vm_id: vm.id, location_id: gcp_location.id)

    click_link "GitHub Runner VM Usage"
    expect(page).to have_css("p", exact_text: "standard: vcpu 0%, hugepage 0% - premium: vcpu 0%, hugepage 0% - aws: vcpus 0, runners 0, VPCs 0 - gcp: vcpus 32, runners 1")
    expect(page.all("#content td").map(&:text)).to eq [
      "TOTAL", "", "300",
      "0", "0", "0", "0", "1", "0",
      "30 / 30", "32 / 32", "0 / 0",
      "0", "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "1",
      "test-installation", "premium", "300",
      "0", "0", "0", "0", "1", "0",
      "30 / 30", "32 / 32", "0 / 0",
      "0", "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "1",
    ]
  end

  it "shows GitHub runner arm64 VM usage" do
    click_link "GitHub Runner VM Usage"
    expect(page.all("#content td").map(&:text)).to eq []

    project = Project.create(name: "test-project")
    project.set_ff_no_alien_runners(true)
    installation = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: project.id, allocator_preferences: {"family_filter" => ["standard"]})
    GithubRunner.create(installation_id: installation.id, repository_name: "test-repo", label: "ubicloud-arm")
    GithubRunner.create(installation_id: installation.id, repository_name: "test-repo", label: "ubicloud")
    other_installation = GithubInstallation.create(installation_id: 456, name: "other-installation", type: "User", project_id: Project.create(name: "other-project").id)
    2.times { GithubRunner.create(installation_id: other_installation.id, repository_name: "test-repo", label: "ubicloud-arm") }
    create_vm_host(arch: "arm64", location_id: Location::GITHUB_RUNNERS_ID, family: "standard", used_cores: 6, total_cores: 24)
    service_project = Project.create(name: "runner-service")
    aws_location = Location.create(name: "eu-central-1", provider: "aws", project_id: service_project.id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
    allow(Config).to receive_messages(github_runner_service_project_id: service_project.id, github_runner_aws_location_id: aws_location.id)
    create_vm(project_id: service_project.id, location_id: aws_location.id, name: "aws-vm", arch: "arm64", vcpus: 8)

    click_link "Show arm64"

    expect(page.title).to eq "Ubicloud Admin - GitHub Runner arm64 VM Usage"
    expect(page).to have_link "Show x64"
    expect(page).to have_css("p", exact_text: "standard: vcpu 25.0%, hugepage 4.27% - aws: vcpus 8, runners 1, VPCs 0")
    expect(page.all("#content td").map(&:text)).to eq [
      "TOTAL", "", "200",
      "3", "0", "0", "0", "0", "0",
      "0 / 6", "0 / 0", "0 / 0",
      "0", "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "other-installation", "premium", "100",
      "2", "0", "0", "0", "0", "0",
      "0 / 4", "0 / 0", "0 / 0",
      "0", "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "test-installation", "standard", "100",
      "1", "0", "0", "0", "0", "0",
      "0 / 2", "0 / 0", "X",
      "0", "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
      "0", "0", "0", "0", "0",
    ]
  end

  it "shows US fleet installations, quotas, hosts and runner capacity" do
    wdc02 = Location::LEASEWEB_WDC02_ID
    big = Project.create(name: "big")
    big.add_quota(quota_id: ProjectQuota.default_quotas["GithubRunnerVCpu"]["id"], value: 1000)
    small = Project.create(name: "small", reputation: "limited")
    us_only = GithubInstallation.create(installation_id: 1, name: "big-us-only", type: "Organization", project_id: big.id, allocator_preferences: {"location_filter" => [wdc02]})
    GithubInstallation.create(installation_id: 2, name: "big-prefers-us", type: "Organization", project_id: big.id, allocator_preferences: {"location_preference" => [wdc02]})
    GithubInstallation.create(installation_id: 3, name: "small-us-or-eu", type: "Organization", project_id: small.id, allocator_preferences: {"location_filter" => [wdc02, Location::HETZNER_FSN1_ID]})
    GithubInstallation.create(installation_id: 4, name: "eu-only", type: "Organization", project_id: small.id, allocator_preferences: {"location_filter" => [Location::HETZNER_FSN1_ID]})

    rows = ->(table) { page.all(".#{table} tbody tr").map { it.all("td").map(&:text) } }

    click_link "US Fleet"
    expect(page.title).to eq "Ubicloud Admin - US Fleet"
    expect(page.all(".us-fleet-quota-table thead th").map(&:text)).to eq ["GithubRunnerVCpu Quota", "x64 Runner vCPUs", "Quota / Fleet"]
    expect(rows.call("us-fleet-quota-table")).to eq [["1128", "0", "-"]]

    x64_runner = create_vm_host(location_id: wdc02, data_center: "WDC02-A", total_cores: 48, total_cpus: 96, used_cores: 8)
    BootImage.create(name: "github-ubuntu-2404", version: "1", vm_host_id: x64_runner.id, size_gib: 75, activated_at: Time.now)
    x64_draining = create_vm_host(location_id: wdc02, data_center: "WDC02-A", allocation_state: "draining", total_cores: 48, total_cpus: 96, used_cores: 2)
    BootImage.create(name: "github-ubuntu-2404", version: "1", vm_host_id: x64_draining.id, size_gib: 75, activated_at: Time.now)
    x64_no_runner = create_vm_host(location_id: wdc02, data_center: "WDC02-B", total_cores: 48, total_cpus: 96, used_cores: 4)
    BootImage.create(name: "ubuntu-noble", version: "1", vm_host_id: x64_no_runner.id, size_gib: 14, activated_at: Time.now)
    BootImage.create(name: "github-ubuntu-2404", version: "1", vm_host_id: x64_no_runner.id, size_gib: 75)
    arm_runner = create_vm_host(location_id: wdc02, data_center: "WDC02-B", arch: "arm64", total_cores: 80, total_cpus: 80, used_cores: 10, used_hugepages_1g: 40, total_hugepages_1g: 300)
    BootImage.create(name: "github-ubuntu-2404", version: "1", vm_host_id: arm_runner.id, size_gib: 75, activated_at: Time.now)
    fsn1_runner = create_vm_host(location_id: Location::HETZNER_FSN1_ID, total_cpus: 96)
    BootImage.create(name: "github-ubuntu-2404", version: "1", vm_host_id: fsn1_runner.id, size_gib: 75, activated_at: Time.now)

    page.refresh
    expect(rows.call("us-fleet-quota-table")).to eq [["1128", "96", "11.75x"]]
    expect(page.all(".us-fleet-installation-table thead th").map(&:text)).to eq ["Installation", "Project", "Reputation", "US Only", "GithubRunnerVCpu Quota"]
    expect(rows.call("us-fleet-installation-table")).to eq [
      ["big-prefers-us", "big", "new", "false", "1000"],
      ["big-us-only", "big", "new", "true", "1000"],
      ["small-us-or-eu", "small", "limited", "false", "128"],
    ]
    expect(page.all(".us-fleet-capacity-table thead th").map(&:text)).to eq ["Arch", "Hosts", "vCPUs", "Hugepages"]
    expect(rows.call("us-fleet-capacity-table")).to eq [
      ["x64", "1", "16 / 96", "16 / 375"],
      ["arm64", "1", "10 / 80", "40 / 300"],
    ]
    expect(page.all(".us-fleet-host-table thead th").map(&:text)).to eq ["Host", "State", "Arch", "Family", "Data Center", "vCPUs", "Hugepages"]
    expect(rows.call("us-fleet-host-table")).to eq [
      [x64_runner.ubid, "accepting", "x64", "standard", "WDC02-A", "16 / 96", "16 / 375"],
      [x64_no_runner.ubid, "accepting", "x64", "standard", "WDC02-B", "8 / 96", "16 / 375"],
      [x64_draining.ubid, "draining", "x64", "standard", "WDC02-A", "4 / 96", "16 / 375"],
      [arm_runner.ubid, "accepting", "arm64", "standard", "WDC02-B", "10 / 80", "40 / 300"],
    ]

    click_link "big-us-only"
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{us_only.ubid}"
  end

  it "shows daily and weekly GitHub runner revenue through today on metal and spilled to AWS and GCP, with weeks starting on Monday and only the total before the first recorded day" do
    rows = -> { page.all(".github-runner-revenue-table tbody tr").map { it.all("td").map(&:text) } }

    today = Date.new(2026, 11, 26)
    this_week = Date.new(2026, 11, 23)
    week_label = ->(week) { (this_week - 7 * week).to_s }
    day_label = ->(day) { (today - day).to_s }
    empty_day = ->(day) { [day_label.call(day), "$0", "$0", "$0", "$0", "$0", "-"] }
    total_only = ->(label, total = "$0") { [label, "-", "-", "-", "-", total, "-"] }

    expect(Date).to receive(:today).at_least(:once) { today }
    click_link "GitHub Runner Revenue"
    expect(page.title).to eq "Ubicloud Admin - GitHub Runner Revenue"
    expect(rows.call).to eq [empty_day.call(0), empty_day.call(1), empty_day.call(2), *(3..7).map { total_only.call(day_label.call(it)) }]

    select "Week", from: "Period"
    click_button "Show Revenue"
    expect(rows.call).to eq (0..7).map { total_only.call(week_label.call(it)) }

    today = Date.new(2026, 12, 26)
    this_week = Date.new(2026, 12, 21)
    project = Project.create(name: "customer")
    resource_id = GithubInstallation.generate_uuid
    runner_rate_id = ->(family) { BillingRate.from_resource_properties("GitHubRunnerMinutes", family, "global")["id"] }
    create_record = lambda do |billing_rate_id, days_ago, amount, resource_tags = {}|
      BillingRecord.create(project_id: project.id, resource_id:, resource_name: "Daily Usage", billing_rate_id:, span: Sequel.pg_range((today - days_ago).to_time...(today - days_ago + 1).to_time), amount:, resource_tags:)
    end
    create_record.call(runner_rate_id.call("standard-2"), 0, 1000000, {"aws_standard_minutes" => 300000, "gcp_standard_minutes" => 100000})
    create_record.call(runner_rate_id.call("standard-2"), 1, 2000000, {"aws_standard_minutes" => 400000, "aws_premium_minutes" => 200000})
    create_record.call(BillingRate.from_resource_properties("VmVCpu", "standard", "hetzner-fsn1")["id"], 1, 2)
    create_record.call(runner_rate_id.call("premium-2"), 3, 500000, {"aws_premium_minutes" => 60000, "gcp_premium_minutes" => 40000})
    create_record.call(runner_rate_id.call("standard-4"), 8, 600240)
    create_record.call(runner_rate_id.call("standard-2"), 22, 800000)
    create_record.call(runner_rate_id.call("standard-2"), 33, 400000)

    recent_weeks = [
      [week_label.call(0), "$2,500", "$1,000", "$800", "$450", "$4,750", "30.5%"],
      [week_label.call(1), "$1,501", "$0", "$0", "$0", "$1,501", "0.0%"],
    ]
    visit "/github-runner-revenue?period=week"
    expect(page.all(".github-runner-revenue-table thead th").map(&:text)).to eq ["Week", "Metal Standard", "Spilled Standard", "Metal Premium", "Spilled Premium", "Total", "Spilled Share"]
    expect(rows.call).to eq [
      *recent_weeks,
      [week_label.call(2), "$0", "$0", "$0", "$0", "$0", "-"],
      [week_label.call(3), "$1,000", "$0", "$0", "$0", "$1,000", "0.0%"],
      total_only.call(week_label.call(4), "$500"),
      *(5..7).map { total_only.call(week_label.call(it)) },
    ]

    fill_in "Count", with: "2"
    click_button "Show Revenue"
    expect(rows.call).to eq recent_weeks

    fill_in "Count", with: "1000000000"
    click_button "Show Revenue"
    expect(page).to have_field("Count", with: "208")
    expect(rows.call.last).to eq total_only.call(week_label.call(207))

    select "Day", from: "Period"
    fill_in "Count", with: "60"
    click_button "Show Revenue"
    expect(page.all(".github-runner-revenue-table thead th").map(&:text)).to eq ["Day", "Metal Standard", "Spilled Standard", "Metal Premium", "Spilled Premium", "Total", "Spilled Share"]
    expect(rows.call).to eq [
      [day_label.call(0), "$750", "$500", "$0", "$0", "$1,250", "40.0%"],
      [day_label.call(1), "$1,750", "$500", "$0", "$250", "$2,500", "30.0%"],
      empty_day.call(2),
      [day_label.call(3), "$0", "$0", "$800", "$200", "$1,000", "20.0%"],
      *(4..7).map { empty_day.call(it) },
      [day_label.call(8), "$1,501", "$0", "$0", "$0", "$1,501", "0.0%"],
      *(9..21).map { empty_day.call(it) },
      [day_label.call(22), "$1,000", "$0", "$0", "$0", "$1,000", "0.0%"],
      *(23..32).map { empty_day.call(it) },
      total_only.call(day_label.call(33), "$500"),
      *(34..59).map { total_only.call(day_label.call(it)) },
    ]

    today = Date.new(2026, 12, 27)
    visit "/github-runner-revenue?period=week&count=2"
    expect(rows.call).to eq recent_weeks

    today = Date.new(2026, 12, 28)
    create_record.call(runner_rate_id.call("standard-2"), 0, 800000)
    visit "/github-runner-revenue?period=week&count=2"
    expect(rows.call).to eq [["2026-12-28", "$1,000", "$0", "$0", "$0", "$1,000", "0.0%"], recent_weeks.first]
  end

  it "shows metal VMs that waited for capacity longer than one minute, oldest first" do
    rows = ->(table) { page.all(".#{table} tbody tr").map { it.all("td").map(&:text) } }
    seconds = ->(text) { text.split(":").map(&:to_i).inject { |total, part| total * 60 + part } }

    click_link "Unallocated VMs"
    expect(page.title).to eq "Ubicloud Admin - Unallocated VMs"
    expect(page).to have_content "No data available for Runner VMs (0) table"
    expect(page).to have_content "No data available for Other VMs (0) table"

    now = Time.now.floor
    project = Project.create(name: "customer")
    installation = GithubInstallation.create(installation_id: 1, name: "test-installation", type: "Organization", project_id: project.id)
    waiting_vm = lambda do |**args|
      vm = create_vm(project_id: project.id, **args)
      Strand.create_with_id(vm, prog: "Vm::Metal::Nexus", label: "start")
      Vm.incr_waiting_for_capacity(vm.id)
      vm
    end
    runner_vm = lambda do |**args|
      vm = waiting_vm.call(location_id: Location::GITHUB_RUNNERS_ID, **args)
      runner = GithubRunner.create(installation_id: installation.id, repository_name: "ubicloud/test", label: "ubicloud-standard-#{vm.vcpus}", vm_id: vm.id, location_id: vm.location_id)
      vm.update(name: runner.ubid)
      runner
    end
    new_runner = runner_vm.call(created_at: now - 2 * 60)
    old_runner = runner_vm.call(created_at: now - 3 * 60 * 60, vcpus: 8)
    waiting_vm.call(name: "new-vm", location_id: Location::HETZNER_HEL1_ID, created_at: now - 5 * 60)
    old_vm = waiting_vm.call(name: "old-vm", created_at: now - 2 * 60 * 60)
    waiting_vm.call(name: "recent-vm", created_at: now - 30)
    waiting_vm.call(name: "allocated-vm", created_at: now - 60 * 60, vm_host_id: create_vm_host.id)
    create_vm(project_id: project.id, name: "not-waiting-vm", created_at: now - 60 * 60)
    GithubRunner.create(installation_id: installation.id, repository_name: "ubicloud/test", label: "ubicloud-standard-2")
    %w[aws gcp].each do |provider|
      location = Location.create(name: "#{provider}-location", display_name: provider, ui_name: provider, visible: true, provider:)
      waiting_vm.call(name: "#{provider}-vm", location_id: location.id, created_at: now - 60 * 60)
    end

    page.refresh
    expect(page.all(".unallocated-runner-vm-table thead th").map(&:text)).to eq ["Runner", "VM", "Installation", "Label", "Waited", "Created At"]
    runner_rows = rows.call("unallocated-runner-vm-table")
    expect(runner_rows.map { seconds.call(it.delete_at(4)) }).to match [be_within(5).of(3 * 60 * 60), be_within(5).of(2 * 60)]
    expect(runner_rows).to eq [
      [old_runner.ubid, old_runner.vm.ubid, "test-installation", "ubicloud-standard-8", (now - 3 * 60 * 60).strftime("%F %T")],
      [new_runner.ubid, new_runner.vm.ubid, "test-installation", "ubicloud-standard-2", (now - 2 * 60).strftime("%F %T")],
    ]
    expect(page.all(".unallocated-other-vm-table thead th").map(&:text)).to eq ["VM", "Location", "Arch", "Family", "vCPUs", "Created At", "Waited", "Project"]
    other_rows = rows.call("unallocated-other-vm-table")
    expect(other_rows.map { seconds.call(it.delete_at(6)) }).to match [be_within(5).of(2 * 60 * 60), be_within(5).of(5 * 60)]
    expect(other_rows).to eq [
      ["old-vm", "hetzner-fsn1", "x64", "standard", "2", (now - 2 * 60 * 60).strftime("%F %T"), "customer"],
      ["new-vm", "hetzner-hel1", "x64", "standard", "2", (now - 5 * 60).strftime("%F %T"), "customer"],
    ]

    click_link "old-vm"
    expect(page.title).to eq "Ubicloud Admin - Vm #{old_vm.ubid}"

    visit "/unallocated-vms"
    click_link old_runner.vm.ubid
    expect(page.title).to eq "Ubicloud Admin - Vm #{old_runner.vm.ubid}"

    visit "/unallocated-vms"
    click_link "test-installation", match: :first
    expect(page.title).to eq "Ubicloud Admin - GithubInstallation #{installation.ubid}"
  end

  it "shows unavailable VMs" do
    project = Project.create(name: "test")
    vm = create_vm(project_id: project.id, name: "active-vm")
    Strand.create_with_id(vm, prog: "Vm::Metal::Nexus", label: "unavailable")

    visit "/"
    click_link "Show Unavailable VMs"
    click_link vm.ubid
    expect(page.title).to eq "Ubicloud Admin - Strand #{vm.ubid}"
    click_link "Subject"
    expect(page.title).to eq "Ubicloud Admin - Vm #{vm.ubid}"
  end

  it "shows footer with the commit hash" do
    now = Time.now.utc
    expect(Time).to receive(:now).and_return(now).at_least(:once)
    expect(Config).to receive(:git_commit_hash).and_return("abc1234").at_least(:once)
    visit "/"
    expect(page).to have_content(now.to_s)
    expect(page).to have_content(/commit: abc1234/)
  end

  it "shows footer without the commit hash" do
    now = Time.now.utc
    expect(Time).to receive(:now).and_return(now).at_least(:once)
    expect(Config).to receive(:git_commit_hash).and_return(nil).at_least(:once)
    visit "/"
    expect(page).to have_content(now.to_s)
    expect(page).to have_no_content(/commit:/)
  end

  it "shows staging environment in footer" do
    expect(Config).to receive(:staging).and_return(true).at_least(:once)
    visit "/"
    expect(page.find("footer")).to have_content("clover-staging")
  end

  it "shows production environment in footer" do
    expect(Config).to receive(:production?).and_return(true).at_least(:once)
    visit "/"
    expect(page.find("footer span.env-production").text).to eq "clover-test"
  end

  it "finds both active and archived VMs by IPv4" do
    host = create_vm_host
    project = Project.create(name: "test")
    active_vm = create_vm(project_id: project.id, name: "active-vm")
    addr1 = Address.create(cidr: "172.16.0.0/24", routed_to_host_id: host.id)
    AssignedVmAddress.create(ip: "172.16.0.1/32", address_id: addr1.id, dst_vm_id: active_vm.id)

    # Archived VM
    archived_vm = create_vm(project_id: project.id, name: "archived-vm")
    addr2 = Address.create(cidr: "172.16.1.0/24", routed_to_host_id: host.id)
    assigned_addr = AssignedVmAddress.create(ip: "172.16.1.1/32", address_id: addr2.id, dst_vm_id: archived_vm.id)
    assigned_addr.destroy
    archived_vm.destroy

    start_time = (Time.now - 60 * 60).utc.strftime("%Y-%m-%d %H:%M:%S")
    end_time = (Time.now + 60 * 60).utc.strftime("%Y-%m-%d %H:%M:%S")
    visit "/vm-by-ipv4"
    fill_in "ips", with: "172.16.0.1, 172.16.1.1,,invalid-ip"
    fill_in "Start (UTC)", with: start_time
    fill_in "End (UTC)", with: end_time
    click_button "Show Virtual Machines"

    expect(page).to have_content("active-vm")
    expect(page).to have_content("archived-vm")
    expect(page).to have_field("Start (UTC)", with: start_time)
    expect(page).to have_field("End (UTC)", with: end_time)
  end

  it "shows a message when no data available" do
    visit "/vm-by-ipv4"
    start_time = Time.parse("#{find_field("Start (UTC)").value} UTC")
    end_time = Time.parse("#{find_field("End (UTC)").value} UTC")
    expect(end_time).to be_within(5).of(Time.now)
    expect(end_time - start_time).to eq 6 * 60 * 60

    fill_in "ips", with: "172.16.0.1, 172.16.1.1,,invalid-ip"
    click_button "Show Virtual Machines"

    expect(page).to have_content("No data available for Virtual Machines table")
  end

  it "rejects time ranges that are longer than 6 hours or not positive" do
    visit "/vm-by-ipv4"
    fill_in "ips", with: "172.16.0.1"
    fill_in "Start (UTC)", with: "2026-12-18 00:00:00"
    fill_in "End (UTC)", with: "2026-12-18 06:00:01"
    click_button "Show Virtual Machines"

    expect(page).to have_flash_error("End time must be after start time, and the time range must be at most 6 hours")
    expect(page).to have_no_content("No data available for Virtual Machines table")
    expect(page).to have_field("End (UTC)", with: "2026-12-18 06:00:01")

    fill_in "End (UTC)", with: "2026-12-18 00:00:00"
    click_button "Show Virtual Machines"
    expect(page).to have_flash_error("End time must be after start time, and the time range must be at most 6 hours")
  end

  it "reads times with a time zone and converts them to UTC" do
    visit "/vm-by-ipv4"
    fill_in "ips", with: "172.16.0.1"
    fill_in "Start (UTC)", with: "2026-12-18T03:00:00+03:00"
    fill_in "End (UTC)", with: "2026-12-18T06:00:00Z"
    click_button "Show Virtual Machines"

    expect(page).to have_content("No data available for Virtual Machines table")
    expect(page).to have_field("Start (UTC)", with: "2026-12-18 00:00:00")
    expect(page).to have_field("End (UTC)", with: "2026-12-18 06:00:00")
  end

  it "raises for invalid times" do
    visit "/vm-by-ipv4"
    fill_in "ips", with: "172.16.0.1"
    fill_in "Start (UTC)", with: "invalid"
    expect { click_button "Show Virtual Machines" }.to raise_error CloverError, "Invalid start or end time"
  end

  describe "theme" do
    it "switches theme via the footer forms" do
      current = -> { page.find("#theme-switcher form.current input")[:value] }
      visit "/"
      expect(page.find("html")[:class]).to eq "theme-system"
      expect(current.call).to eq "System"

      within("#theme-switcher") { click_button "Dark" }
      expect(page.find("html")[:class]).to eq "theme-dark"
      expect(current.call).to eq "Dark"

      within("#theme-switcher") { click_button "Light" }
      expect(page.find("html")[:class]).to eq "theme-light"
      expect(current.call).to eq "Light"

      within("#theme-switcher") { click_button "System" }
      expect(page.find("html")[:class]).to eq "theme-system"
      expect(current.call).to eq "System"
    end
  end

  describe "archived-record-by-id" do
    it "finds archived records" do
      (vm = create_vm(name: "archived-vm")).destroy
      visit "/"
      click_link "Find Archived Record by ID"

      within("#archived_record_form") do
        fill_in "id", with: vm.ubid
        click_button "Find Archived Record"
      end
      expect(page).to have_content("archived-vm")
      expect(page).to have_content(vm.id)
      expect(page).to have_link(vm.ubid, href: "/model/Vm/#{vm.ubid}")

      within("#archived_record_form") do
        fill_in "id", with: vm.id
        click_button "Find Archived Record"
      end
      expect(page).to have_content("archived-vm")
      expect(page).to have_content(vm.id)
      expect(page).to have_link(vm.ubid, href: "/model/Vm/#{vm.ubid}")
    end

    it "uses model_name from select when provided" do
      (vm = create_vm(name: "archived-vm")).destroy
      visit "/archived-record-by-id"

      within("#archived_record_form") do
        fill_in "id", with: vm.ubid
        select "Vm", from: "model_name"
        fill_in "days", with: "10"
        click_button "Find Archived Record"
      end
      expect(page).to have_content("archived-vm")

      within("#archived_record_form") do
        fill_in "id", with: vm.id
        select "Vm", from: "model_name"
        fill_in "days", with: "10"
        click_button "Find Archived Record"
      end
      expect(page).to have_content("archived-vm")
    end

    it "fails for invalid UBID format" do
      visit "/archived-record-by-id"

      within("#archived_record_form") do
        fill_in "id", with: "invalid-ubid"
      end
      expect { click_button "Find Archived Record" }.to raise_error CloverError, "Invalid UBID or UUID provided"
    end

    it "fails for invalid UBID with valid basic format" do
      visit "/archived-record-by-id"

      within("#archived_record_form") do
        fill_in "id", with: "xx345678901234567890123456"
      end
      expect { click_button "Find Archived Record" }.to raise_error CloverError, "Invalid UBID provided"
    end

    it "fails when can't determine model" do
      visit "/archived-record-by-id"

      within("#archived_record_form") do
        fill_in "id", with: "etcvcrc8s9hj6pgxt426mgq14y"
      end
      expect { click_button "Find Archived Record" }.to raise_error CloverError, "Could not determine model name from ID"
    end

    it "shows message when no archived records found" do
      visit "/archived-record-by-id"

      within("#archived_record_form") do
        fill_in "id", with: "vmre9wb1wy0t0kfhbd71ztqx6e"
        click_button "Find Archived Record"
      end
      expect(page).to have_content("No data available")

      within("#archived_record_form") do
        fill_in "id", with: "vmvkaj2e36325kgjq88a1994dp"
        click_button "Find Archived Record"
      end
      expect(page).to have_content("No data available")
    end

    it "respects days parameter limits" do
      (vm = create_vm(name: "archived-vm")).destroy

      visit "/archived-record-by-id"

      # Test max limit (15)
      within("#archived_record_form") do
        fill_in "id", with: vm.ubid
        fill_in "days", with: "30"
        click_button "Find Archived Record"
      end
      expect(page).to have_field("days", with: "15")

      # Test default (5) when no value provided
      within("#archived_record_form") do
        fill_in "id", with: vm.ubid
        fill_in "days", with: nil
        click_button "Find Archived Record"
      end
      expect(page).to have_field("days", with: "5")
    end
  end

  describe "audit log" do
    let(:project) { Project.create(name: "Test") }
    let(:user) { Account.create(email: "test@example.com") }

    def insert_audit_log(project_id: project.id, subject_id: user.id, object_ids: [], action: "create", ubid_type: "vm", at: Sequel::CURRENT_TIMESTAMP, id: Sequel::DEFAULT)
      DB[:audit_log].returning(:id).insert(
        id:,
        at:,
        ubid_type:,
        action:,
        project_id:,
        subject_id:,
        object_ids: Sequel.pg_array(object_ids, :uuid),
      ).first[:id]
    end

    def audit_log_content
      page.all("#audit-log-search-results td:not(:first-child):not(:only-child)").map(&:text)
    end

    it "can list audit log entries" do
      insert_audit_log

      visit "/"
      click_link "View Audit Logs"

      expect(page.title).to eq("Ubicloud Admin - Audit Log")
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, ""]
    end

    it "can filter by project" do
      project2 = Project.create(name: "Test2")
      insert_audit_log(id: UBID.generate_from_time("a1", Time.now - 10).to_uuid)
      insert_audit_log(project_id: project2.id, action: "destroy", id: UBID.generate_from_time("a1", Time.now).to_uuid)

      visit "/audit-log"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project2.ubid, "vm/destroy", user.ubid, "",
      ]

      fill_in "Project", with: project2.ubid
      click_button "Search"
      expect(audit_log_content).to eq [project2.ubid, "vm/destroy", user.ubid, ""]

      click_link project2.ubid
      expect(page.title).to eq("Ubicloud Admin - Project #{project2.ubid}")

      click_link "View Audit Log"
      expect(audit_log_content).to eq [project2.ubid, "vm/destroy", user.ubid, ""]

      click_link "Older Results"
      expect(audit_log_content).to eq []

      at = Date.today << 7
      insert_audit_log(at:)
      insert_audit_log(project_id: project2.id, action: "destroy", at:)
      page.refresh
      expect(audit_log_content).to eq [project2.ubid, "vm/destroy", user.ubid, ""]
    end

    it "can filter by action" do
      insert_audit_log(id: UBID.generate_from_time("a1", Time.now - 10).to_uuid)
      insert_audit_log(action: "destroy", id: UBID.generate_from_time("a1", Time.now).to_uuid)
      insert_audit_log(ubid_type: "ps", at: Date.today << 1)

      visit "/audit-log"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project.ubid, "vm/destroy", user.ubid, "",
        project.ubid, "ps/create", user.ubid, "",
      ]

      fill_in "Action", with: "vm"
      click_button "Search"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project.ubid, "vm/destroy", user.ubid, "",
      ]

      fill_in "Action", with: "create"
      click_button "Search"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project.ubid, "ps/create", user.ubid, "",
      ]

      fill_in "Action", with: "vm/create"
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, ""]

      visit "/audit-log?limit=2"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project.ubid, "vm/destroy", user.ubid, "",
      ]

      click_link "Next Page"
      expect(audit_log_content).to eq [
        project.ubid, "ps/create", user.ubid, "",
      ]

      visit "/audit-log?limit=1&action=create"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
      ]

      click_link "Next Page"
      expect(audit_log_content).to eq [
        project.ubid, "ps/create", user.ubid, "",
      ]

      visit "/audit-log?limit=a"
      expect(audit_log_content).to eq [
        project.ubid, "vm/create", user.ubid, "",
        project.ubid, "vm/destroy", user.ubid, "",
        project.ubid, "ps/create", user.ubid, "",
      ]
    end

    it "can filter by subject UBID" do
      other_account_ubid = Account.generate_ubid
      insert_audit_log(object_ids: [other_account_ubid.to_uuid])
      insert_audit_log(subject_id: other_account_ubid.to_uuid)

      visit "/audit-log"
      fill_in "Account", with: user.ubid
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, other_account_ubid.to_s]

      user.update(name: "Test User")
      fill_in "Account", with: user.name
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, other_account_ubid.to_s]

      fill_in "Account", with: user.email
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, other_account_ubid.to_s]

      click_link user.ubid
      expect(page.title).to eq("Ubicloud Admin - Account #{user.ubid}")

      click_link "View Audit Log"
      expect(page.title).to eq("Ubicloud Admin - Audit Log")
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, other_account_ubid.to_s]

      fill_in "Account", with: "NoMatch"
      click_button "Search"
      expect(audit_log_content).to eq []
    end

    it "can filter by object UBID" do
      vm = Prog::Vm::Nexus.assemble("k y", project.id, name: "vm-test").subject
      vm2 = Prog::Vm::Nexus.assemble("t y", project.id, name: "vm-test2").subject
      insert_audit_log(object_ids: [vm.id])
      insert_audit_log(object_ids: [vm2.id])

      visit "/audit-log"
      fill_in "Object", with: vm.ubid
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, vm.ubid]

      click_link vm.ubid
      expect(page.title).to eq("Ubicloud Admin - Vm #{vm.ubid}")

      click_link "View Audit Log"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, vm.ubid]
    end

    it "can filter by date, including correct pagination at same timestamp" do
      other_account_ubid = Account.generate_ubid
      Date.today
      really_old_date = Date.new(2025, 7)
      old_date = Date.new(2026)
      new_date = Date.new(2026, 5)
      al_ubid1 = UBID.generate_from_time("a1", Time.now - 10)
      al_ubid2 = UBID.generate_from_time("a1", Time.now)
      insert_audit_log(at: really_old_date, action: "update", id: al_ubid1.to_uuid)
      insert_audit_log(at: really_old_date, subject_id: other_account_ubid.to_uuid, id: al_ubid2.to_uuid)
      insert_audit_log(at: old_date)
      insert_audit_log(at: new_date, action: "destroy")

      visit "/audit-log"
      fill_in "End Date", with: "2026-08-01"
      click_button "Search"
      expect(audit_log_content).to eq [project.ubid, "vm/destroy", user.ubid, ""]

      click_link "Older Results"
      expect(audit_log_content).to eq [project.ubid, "vm/create", user.ubid, ""]

      click_link "Older Results"
      expect(audit_log_content).to eq [
        project.ubid, "vm/update", user.ubid, "",
        project.ubid, "vm/create", other_account_ubid.to_s, "",
      ]

      fill_in "End Date", with: "2025-09-01"
      click_button "Search"
      expect(audit_log_content).to eq [
        project.ubid, "vm/update", user.ubid, "",
        project.ubid, "vm/create", other_account_ubid.to_s, "",
      ]

      visit(page.current_url + "&limit=1")
      expect(audit_log_content).to eq [project.ubid, "vm/update", user.ubid, ""]

      click_link "Next Page"
      expect(audit_log_content).to eq [project.ubid, "vm/create", other_account_ubid.to_s, ""]

      visit(page.current_url[0...-1])
      expect(audit_log_content).to eq [
        project.ubid, "vm/update", user.ubid, "",
      ]

      fill_in "End Date", with: "2026-03-aa"
      click_button "Search"
      expect(audit_log_content).to eq []
    end
  end

  describe "format_bytes" do
    let(:app) { described_class.allocate }

    it "formats bytes" do
      expect(app.format_bytes(0)).to eq "0B"
      expect(app.format_bytes(1023)).to eq "1023B"
    end

    it "formats kibibytes" do
      expect(app.format_bytes(1024)).to eq "1.0KiB"
      expect(app.format_bytes(1600)).to eq "1.6KiB"
      expect(app.format_bytes(1024**2 - 1)).to eq "1024.0KiB"
    end

    it "formats mebibytes" do
      expect(app.format_bytes(1024**2)).to eq "1.0MiB"
      expect(app.format_bytes(1024**2 * 5.55)).to eq "5.6MiB"
      expect(app.format_bytes(1024**3 - 1)).to eq "1024.0MiB"
    end

    it "formats gibibytes" do
      expect(app.format_bytes(1024**3)).to eq "1.0GiB"
      expect(app.format_bytes(1024**3 * 2.25)).to eq "2.3GiB"
    end
  end

  describe "format_seconds" do
    let(:app) { described_class.allocate }

    it "formats zero" do
      expect(app.format_seconds(0)).to eq "00:00:00"
    end

    it "formats seconds only" do
      expect(app.format_seconds(45)).to eq "00:00:45"
    end

    it "formats minutes and seconds" do
      expect(app.format_seconds(125)).to eq "00:02:05"
    end

    it "formats hours, minutes, and seconds" do
      expect(app.format_seconds(3661)).to eq "01:01:01"
    end

    it "format allows for more than 2 digits in hour" do
      expect(app.format_seconds(999999)).to eq "277:46:39"
    end
  end

  describe "authentication audit log" do
    let(:user) { create_account }

    def insert_account_audit_log(account_id:, message: "login", metadata: {"ip" => "127.0.0.1"}, at: Sequel::CURRENT_TIMESTAMP)
      DB[:account_authentication_audit_log].returning(:id).insert(
        account_id:,
        message:,
        metadata: Sequel.pg_jsonb(metadata),
        at:,
      ).first[:id]
    end

    def audit_log_content
      page.all("#audit-log-search-results td:not(:first-child):not(:only-child)").map(&:text)
    end

    it "can view authentication audit log entries" do
      insert_account_audit_log(account_id: user.id, message: "login", metadata: {"ip" => "1.2.3.4"})

      click_link "View Authentication Audit Logs"

      expect(page.title).to eq("Ubicloud Admin - Authentication Audit Log")
      expect(audit_log_content).to eq ["login", user.ubid, "ip: 1.2.3.4"]
    end

    it "can filter by action" do
      insert_account_audit_log(account_id: user.id, message: "login")
      insert_account_audit_log(account_id: user.id, message: "login_failure")

      click_link "View Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "login", user.ubid, "ip: 127.0.0.1",
        "login_failure", user.ubid, "ip: 127.0.0.1",
      ]

      click_link "login_failure"
      expect(audit_log_content).to eq ["login_failure", user.ubid, "ip: 127.0.0.1"]

      fill_in "Action", with: "login"
      click_button "Search"
      expect(audit_log_content).to eq ["login", user.ubid, "ip: 127.0.0.1"]
    end

    it "can filter by metadata" do
      insert_account_audit_log(account_id: user.id, message: "login", metadata: {"ip" => "1.2.3.4"})
      insert_account_audit_log(account_id: user.id, message: "login_failure", metadata: {"ip" => "9.9.9.9"})

      click_link "View Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "login", user.ubid, "ip: 1.2.3.4",
        "login_failure", user.ubid, "ip: 9.9.9.9",
      ]

      click_link "ip: 1.2.3.4"
      expect(audit_log_content).to eq ["login", user.ubid, "ip: 1.2.3.4"]

      fill_in "Metadata", with: "ip=9.9.9.9"
      click_button "Search"
      expect(audit_log_content).to eq ["login_failure", user.ubid, "ip: 9.9.9.9"]
    end

    it "can filter by account name, email, and ubid" do
      user.update(name: "Test-Name")
      other = create_account("other@example.com", with_project: false)
      other.update(name: "Other-Name")
      insert_account_audit_log(account_id: user.id, message: "login")
      insert_account_audit_log(account_id: other.id, message: "login_failure")

      click_link "View Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "login", user.ubid, "ip: 127.0.0.1",
        "login_failure", other.ubid, "ip: 127.0.0.1",
      ]

      click_link user.ubid
      expect(page.title).to eq("Ubicloud Admin - Account #{user.ubid}")
      click_link "View Authentication Audit Log"
      expect(audit_log_content).to eq ["login", user.ubid, "ip: 127.0.0.1"]

      fill_in "Account", with: "Other-Name"
      click_button "Search"
      expect(audit_log_content).to eq ["login_failure", other.ubid, "ip: 127.0.0.1"]

      fill_in "Account", with: user.email
      click_button "Search"
      expect(audit_log_content).to eq ["login", user.ubid, "ip: 127.0.0.1"]

      fill_in "Account", with: other.ubid
      click_button "Search"
      expect(audit_log_content).to eq ["login_failure", other.ubid, "ip: 127.0.0.1"]

      fill_in "Account", with: "not-a-ubid-or-name"
      click_button "Search"
      expect(audit_log_content).to be_empty
    end

    it "does not show pagination link for invalid end date" do
      insert_account_audit_log(account_id: user.id)

      visit "/authentication-audit-log?end=2026-03-aa"
      expect(audit_log_content).to be_empty
      expect(page).to have_no_link("Older Results")
      expect(page).to have_no_link("Next Page")
    end
  end

  describe "admin authentication audit log" do
    def insert_account_audit_log(account_id: DB[:admin_account].where(login: "admin").get(:id), message: "login", metadata: {"ip" => "127.0.0.1"}, at: Sequel::CURRENT_TIMESTAMP)
      DB[:admin_account_authentication_audit_log].returning(:id).insert(
        account_id:,
        message:,
        metadata: Sequel.pg_jsonb(metadata),
        at:,
      ).first[:id]
    end

    def audit_log_content
      page.all("#audit-log-search-results td:not(:first-child):not(:only-child)").map(&:text)
    end

    before do
      DB[:admin_account_authentication_audit_log].delete
    end

    it "can view authentication audit log entries" do
      insert_account_audit_log

      click_link "View Admin Authentication Audit Logs"

      expect(page.title).to eq("Ubicloud Admin - Admin Authentication Audit Log")
      expect(audit_log_content).to eq ["login", "admin", "ip: 127.0.0.1"]
    end

    it "can filter by action" do
      insert_account_audit_log
      insert_account_audit_log(message: "login_failure")

      click_link "View Admin Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "login", "admin", "ip: 127.0.0.1",
        "login_failure", "admin", "ip: 127.0.0.1",
      ]

      click_link "login_failure"
      expect(audit_log_content).to eq ["login_failure", "admin", "ip: 127.0.0.1"]

      fill_in "Action", with: "login"
      click_button "Search"
      expect(audit_log_content).to eq ["login", "admin", "ip: 127.0.0.1"]
    end

    it "can filter by metadata" do
      insert_account_audit_log(metadata: {"ip" => "1.2.3.4"})
      insert_account_audit_log(message: "login_failure", metadata: {"ip" => "9.9.9.9"})

      click_link "View Admin Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "login", "admin", "ip: 1.2.3.4",
        "login_failure", "admin", "ip: 9.9.9.9",
      ]

      click_link "ip: 1.2.3.4"
      expect(audit_log_content).to eq ["login", "admin", "ip: 1.2.3.4"]

      fill_in "Metadata", with: "ip=9.9.9.9"
      click_button "Search"
      expect(audit_log_content).to eq ["login_failure", "admin", "ip: 9.9.9.9"]
    end

    it "can filter by account login and ubid" do
      described_class.create_admin_account("other-admin")
      insert_account_audit_log
      insert_account_audit_log(account_id: DB[:admin_account].where(login: "other-admin").get(:id), message: "login_failure")

      click_link "View Admin Authentication Audit Logs"
      expect(audit_log_content).to eq [
        "create_account", "other-admin", "",
        "login", "admin", "ip: 127.0.0.1",
        "login_failure", "other-admin", "ip: 127.0.0.1",
      ]

      click_link "admin"
      expect(audit_log_content).to eq ["login", "admin", "ip: 127.0.0.1"]

      fill_in "Account", with: "other-admin"
      click_button "Search"
      expect(audit_log_content).to eq [
        "create_account", "other-admin", "",
        "login_failure", "other-admin", "ip: 127.0.0.1",
      ]

      fill_in "Account", with: "not-a-ubid-or-name"
      click_button "Search"
      expect(audit_log_content).to be_empty
    end
  end

  describe "cogs" do
    def create_cogs_host(server_model: nil, monthly_price: nil, currency: nil, **args)
      host = create_vm_host(**args)
      if server_model || monthly_price
        VmHostInventory.create(server_model:, monthly_price:, currency:) { it.id = host.id }
      end
      host
    end

    def create_minio_server(vm_host)
      cluster = MinioCluster.create(
        location_id: Location::HETZNER_FSN1_ID,
        name: "minio-cluster-name",
        admin_user: "minio-admin",
        admin_password: "dummy-password",
        root_cert_1: "dummy-root-cert-1",
        root_cert_2: "dummy-root-cert-2",
        project_id: Project.create(name: "minio-project").id,
      )
      pool = MinioPool.create(cluster_id: cluster.id, start_index: 0, server_count: 1, drive_count: 1, storage_size_gib: 100, vm_size: "standard-2")
      MinioServer.create(minio_pool_id: pool.id, vm_id: create_vm(vm_host_id: vm_host.id).id, index: 0)
    end

    it "shows inventory and runner tables with the default conversion rate" do
      create_cogs_host(total_cpus: 16, total_cores: 8, total_hugepages_1g: 52, server_model: "AX102", monthly_price: 100, currency: "EUR")
      hel1_host = create_cogs_host(location_id: Location::HETZNER_HEL1_ID, total_cpus: 96, used_cores: 10, total_hugepages_1g: 368, used_hugepages_1g: 50, server_model: "AX162-R", monthly_price: 400, currency: "EUR")
      # Draining hosts still cost money, so they stay included.
      create_cogs_host(location_id: Location::LEASEWEB_WDC02_ID, allocation_state: "draining", total_cpus: 128, total_cores: 64, total_hugepages_1g: 500, server_model: "HPE RL300", monthly_price: 5000, currency: "USD")
      create_cogs_host(location_id: Location::GITHUB_RUNNERS_ID, family: "premium", total_cpus: 16, total_cores: 8, used_cores: 6, total_hugepages_1g: 52, used_hugepages_1g: 48, server_model: "AX102-U", monthly_price: 50, currency: "EUR")
      create_cogs_host(location_id: Location::GITHUB_RUNNERS_ID, total_cpus: 96, used_cores: 30, total_hugepages_1g: 368, used_hugepages_1g: 240, server_model: "AX162-R", monthly_price: 400, currency: "EUR")
      create_cogs_host(location_id: Location::GITHUB_RUNNERS_ID, arch: "arm64", total_cpus: 80, total_cores: 80, used_cores: 40, total_hugepages_1g: 320, used_hugepages_1g: 128, server_model: "RX220", monthly_price: 220, currency: "EUR")
      # A host with an empty inventory row and no learned cpus contributes
      # zero cost and zero sellable vCPUs.
      empty_inventory_host = create_cogs_host
      VmHostInventory.create { it.id = empty_inventory_host.id }
      # Excluded: a host without an inventory row, a host running a Minio
      # server, a host outside the listed locations, and an unprepared host.
      create_cogs_host(total_cpus: 16, total_hugepages_1g: 52)
      create_minio_server(create_cogs_host(total_cpus: 16, total_hugepages_1g: 52, server_model: "AX102", monthly_price: 999, currency: "EUR"))
      create_cogs_host(location_id: Location[name: "hetzner-ai"].id, total_cpus: 16, total_hugepages_1g: 52, server_model: "AX102", monthly_price: 999, currency: "EUR")
      create_cogs_host(allocation_state: "unprepared", total_cpus: 16, total_hugepages_1g: 52, server_model: "AX102", monthly_price: 999, currency: "EUR")

      create_vm(vm_host_id: hel1_host.id, vcpus: 4, cpu_percent_limit: 400)
      create_vm(vm_host_id: hel1_host.id, family: "burstable", vcpus: 1, cpu_percent_limit: 50)
      PostgresServer.create(resource_id: PostgresResource.generate_uuid, timeline: create_postgres_timeline(location_id: Location::HETZNER_HEL1_ID), version: PostgresResource.default_version, vm_id: create_vm(vm_host_id: hel1_host.id, vcpus: 8, cpu_percent_limit: nil).id)
      project = Project.create(name: "k8s-project")
      k8s_ps = PrivateSubnet.create(name: "k8s-ps", project_id: project.id, location_id: Location::HETZNER_HEL1_ID, net4: "10.1.0.0/26", net6: "fdfb::/64")
      cluster = KubernetesCluster.create(project_id: project.id, name: "k8s-cluster", private_subnet_id: k8s_ps.id, location_id: Location::HETZNER_HEL1_ID, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first, target_node_size: "standard-2")
      KubernetesNode.create(kubernetes_cluster_id: cluster.id, vm_id: create_vm(vm_host_id: hel1_host.id, vcpus: 2).id)

      click_link "VM Host COGS"
      expect(page.title).to eq "Ubicloud Admin - VM Host COGS"
      expect(find_by_id("rate").value).to eq "1.09"

      expect(page.all(".cogs-by-location-table td").map(&:text)).to eq [
        "hetzner-fsn1", "2", "13", "4 / 16 (25%)", "32 / 427 (7%)", "0", "0", "0", "$16.77", "$109.00",
        "hetzner-hel1", "1", "92", "20 / 96 (21%)", "50 / 368 (14%)", "4.5", "8", "2", "$9.48", "$436.00",
        "leaseweb-wdc02", "1", "125", "4 / 128 (3%)", "16 / 500 (3%)", "0", "0", "0", "$80.00", "$5,000.00",
      ]
      expect(page.all(".cogs-by-location-table td .cost").map(&:text)).to eq [
        "$16.77", "$109.00", "$9.48", "$436.00", "$80.00", "$5,000.00",
      ]

      expect(page.all(".cogs-by-type-table td").map(&:text)).to eq [
        "AX102", "1", "13", "4 / 16 (25%)", "16 / 52 (31%)", "0", "0", "0", "$16.77", "$109.00",
        "AX162", "1", "92", "20 / 96 (21%)", "50 / 368 (14%)", "4.5", "8", "2", "$9.48", "$436.00",
        "HPE RL300", "1", "125", "4 / 128 (3%)", "16 / 500 (3%)", "0", "0", "0", "$80.00", "$5,000.00",
        "unknown", "1", "0", "0 / 0", "16 / 375 (4%)", "0", "0", "0", "-", "$0.00",
      ]

      expect(page.all(".cogs-runners-by-type-table td").map(&:text)).to eq [
        "AX102", "x64", "premium", "1", "13", "$8.38", "$12.72", "12 / 16 (75%)", "48 / 52 (92%)",
        "AX162", "x64", "standard", "1", "92", "$9.48", "$101.73", "60 / 96 (63%)", "240 / 368 (65%)",
        "RX220", "arm64", "standard", "1", "79", "$6.07", "$55.95", "40 / 80 (50%)", "128 / 320 (40%)",
      ]

      expect(page.all(".cogs-runners-by-family-table td").map(&:text)).to eq [
        "premium", "x64", "1", "13", "$8.38", "$12.72", "12 / 16 (75%)", "48 / 52 (92%)",
        "standard", "arm64", "1", "79", "$6.07", "$55.95", "40 / 80 (50%)", "128 / 320 (40%)",
        "standard", "x64", "1", "92", "$9.48", "$101.73", "60 / 96 (63%)", "240 / 368 (65%)",
      ]
    end

    it "recalculates with a submitted conversion rate" do
      create_cogs_host(total_cpus: 16, total_cores: 8, total_hugepages_1g: 52, server_model: "AX102", monthly_price: 100, currency: "EUR")

      click_link "VM Host COGS"
      fill_in "EUR/USD Rate", with: "2"
      click_button "Recalculate"
      expect(find_by_id("rate").value).to eq "2.0"
      expect(page.all(".cogs-by-location-table td").map(&:text)).to eq [
        "hetzner-fsn1", "1", "13", "4 / 16 (25%)", "16 / 52 (31%)", "0", "0", "0", "$30.77", "$200.00",
      ]
    end

    it "accepts conversion rates at the bounds of the allowed range" do
      visit "/cogs?rate=0.1"
      expect(find_by_id("rate").value).to eq "0.1"
      visit "/cogs?rate=9.99"
      expect(find_by_id("rate").value).to eq "9.99"
    end

    it "raises for an invalid conversion rate" do
      expect { visit "/cogs?rate=abc" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=0" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=-1" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=NaN" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=Infinity" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=0.09" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=10" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=1e1000000" }.to raise_error(CloverError, "invalid conversion rate")
      expect { visit "/cogs?rate=1e-1000000" }.to raise_error(CloverError, "invalid conversion rate")
    end
  end

  it "shows VM Host Usage filtered by location" do
    vm_host = create_vm_host(data_center: "FSN1-DC1", total_cores: 48, used_cores: 4, total_hugepages_1g: 375, used_hugepages_1g: 32, os_version: "ubuntu-24.04")
    HostProvider.create do
      it.id = vm_host.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    VmHostInventory.create(server_model: "AX102", uplink: "1Gbps") { it.id = vm_host.id }
    StorageDevice.create(name: "nvme0", total_storage_gib: 1000, available_storage_gib: 600, vm_host_id: vm_host.id)
    StorageDevice.create(name: "nvme1", total_storage_gib: 500, available_storage_gib: 100, vm_host_id: vm_host.id)
    BootImage.create(name: "ubuntu-jammy", version: "1", vm_host_id: vm_host.id, size_gib: 14)
    BootImage.create(name: "ubuntu-jammy", version: "2", vm_host_id: vm_host.id, size_gib: 14)
    BootImage.create(name: "ubuntu-noble", version: "1", vm_host_id: vm_host.id, size_gib: 14)
    create_vm(vm_host_id: vm_host.id)
    create_vm(vm_host_id: vm_host.id)

    # A host in another location that must be excluded by the location filter.
    create_vm_host(location_id: Location::GITHUB_RUNNERS_ID)

    click_link "VM Host Usage"
    expect(page.title).to eq "Ubicloud Admin - VM Host Usage"

    # No results are shown until a search is performed.
    expect(page).to have_no_css(".vm-host-usage-table")

    click_button "Search"
    headers = page.all(".vm-host-usage-table thead th").map(&:text)
    expect(headers).to include("location", "provider", "os_version", "server_model", "uplink")
    expect(page.all(".vm-host-usage-table tbody tr").size).to eq 2
    expect(page.find(".vm-host-usage-table caption").text).to eq "VM Hosts (2)"

    select "hetzner-fsn1", from: "Location"
    click_button "Search"
    row = page.all(".vm-host-usage-table tbody tr").map { it.all("td").map(&:text) }
    expect(row.size).to eq 1
    expect(page.find(".vm-host-usage-table caption").text).to eq "VM Hosts (1)"
    expect(row.first).to include(vm_host.ubid, "accepting", "FSN1-DC1", "hetzner", "standard", "ubuntu-24.04", "AX102", "1Gbps", "2", "4 / 48", "32 / 375", "800 / 1500", "0 / 0", "2")
  end

  it "filters VM Host Usage by arch, total_cores, state and provider, composing filters" do
    x64_48 = create_vm_host(arch: "x64", total_cores: 48, allocation_state: "accepting")
    x64_96 = create_vm_host(arch: "x64", total_cores: 96, allocation_state: "draining")
    arm_48 = create_vm_host(arch: "arm64", total_cores: 48, allocation_state: "accepting")
    HostProvider.create do
      it.id = x64_96.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::LEASEWEB_PROVIDER_NAME
    end
    ubids = lambda { page.all(".vm-host-usage-table tbody tr").map { it.all("td").map(&:text).first } }

    click_link "VM Host Usage"
    select "arm64", from: "Arch"
    click_button "Search"
    expect(ubids.call).to eq([arm_48.ubid])

    visit "/vm-host-usage"
    select "96", from: "Cores"
    click_button "Search"
    expect(ubids.call).to eq([x64_96.ubid])

    visit "/vm-host-usage"
    select "draining", from: "State"
    click_button "Search"
    expect(ubids.call).to eq([x64_96.ubid])

    visit "/vm-host-usage"
    select "leaseweb", from: "Provider"
    click_button "Search"
    expect(ubids.call).to eq([x64_96.ubid])

    visit "/vm-host-usage"
    click_button "Search"
    expect(ubids.call).to eq([x64_48.ubid, arm_48.ubid, x64_96.ubid].sort)

    # Composed arch + cores + state filter.
    select "x64", from: "Arch"
    select "48", from: "Cores"
    select "accepting", from: "State"
    click_button "Search"
    expect(ubids.call).to eq([x64_48.ubid])
  end

  it "shows Customer Usage with resources, vcpu usage, and spend, ordered by vcpus" do
    big = Project.create(name: "big-customer")
    small = Project.create(name: "small-customer")
    service_project = Project.create(name: "internal-service")
    Project.create(name: "empty-customer") # no resources or invoices; never appears

    ac1 = create_account("a@ibi.com", with_project: false)
    ac2 = create_account("b@ibi.com", with_project: false)
    ac3 = create_account("c@ibi.com", with_project: false)
    DB[:access_tag].insert(project_id: big.id, hyper_tag_id: ac1.id)
    DB[:access_tag].insert(project_id: big.id, hyper_tag_id: ac2.id)
    DB[:access_tag].insert(project_id: big.id, hyper_tag_id: ac3.id)
    ac2.update(created_at: Time.now - 100)

    big_label = "big-customer (b@ibi.com)"

    reload = -> { visit "/customer-usage" }
    rows = -> { page.all(".customer-usage-table tbody tr").map { it.all("td").map(&:text) } }

    # Before any project has resources or invoices, there are no customers.
    click_link "Customer Usage"
    expect(page.title).to eq "Ubicloud Admin - Customer Usage"
    expect(page).to have_no_css(".customer-usage-table")
    expect(page).to have_content("No data available")

    create_vm(project_id: big.id, vcpus: 8)
    reload.call
    expect(page.all(".customer-usage-table thead th").map(&:text)).to eq(["Project", "Reputation", "VMs", "PostgreSQL", "Kubernetes", "Runners", "Total vCPUs", "Total Spend"])
    expect(rows.call).to eq([[big_label, "new", "1", "0", "0", "0", "8", "$0.00"]])

    pg = create_postgres_resource(project: big, location_id: Location::HETZNER_FSN1_ID)
    create_postgres_server(resource: pg).vm.update(project_id: service_project.id)
    reload.call
    expect(rows.call).to eq([[big_label, "new", "1", "1", "0", "0", "10", "$0.00"]])

    k8s_ps = PrivateSubnet.create(name: "k8s-ps", project_id: big.id, location_id: Location::HETZNER_FSN1_ID, net4: "10.1.0.0/26", net6: "fdfb::/64")
    kc = KubernetesCluster.create(project_id: big.id, name: "k8s-cluster", private_subnet_id: k8s_ps.id, location_id: Location::HETZNER_FSN1_ID, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first, target_node_size: "standard-2")
    KubernetesNode.create(kubernetes_cluster_id: kc.id, vm_id: create_vm(project_id: service_project.id, vcpus: 4, name: "k8s-node-vm").id)
    reload.call
    expect(rows.call).to eq([[big_label, "new", "1", "1", "1", "0", "14", "$0.00"]])

    installation = GithubInstallation.create(installation_id: 99, name: "gh-org", type: "Organization", project_id: big.id)
    gh_vm = create_vm(project_id: service_project.id, vcpus: 2, name: "gh-runner-vm")
    GithubRunner.create(vm_id: gh_vm.id, location_id: gh_vm.location_id, repository_name: "repo", label: "ubicloud", installation_id: installation.id)
    reload.call
    expect(rows.call).to eq([[big_label, "new", "1", "1", "1", "1", "16", "$0.00"]])

    Invoice.create(project_id: big.id, invoice_number: "2601-big-01", content: {cost: 10.0}, begin_time: "2025-01-01", end_time: "2025-02-01")
    Invoice.create(project_id: big.id, invoice_number: "2602-big-02", content: {cost: 5.5}, begin_time: "2025-02-01", end_time: "2025-03-01")
    reload.call
    expect(rows.call).to eq([[big_label, "new", "1", "1", "1", "1", "16", "$15.50"]])

    create_vm(project_id: small.id, vcpus: 2)
    Invoice.create(project_id: small.id, invoice_number: "2601-small-01", content: {cost: 1.0}, begin_time: "2025-01-01", end_time: "2025-02-01")
    reload.call
    expect(rows.call).to eq([
      [big_label, "new", "1", "1", "1", "1", "16", "$15.50"],
      ["small-customer", "new", "1", "0", "0", "0", "2", "$1.00"],
    ])

    DB[:access_tag].insert(project_id: small.id, hyper_tag_id: create_account("x@small.com", with_project: false).id)
    reload.call
    expect(rows.call).to eq([
      [big_label, "new", "1", "1", "1", "1", "16", "$15.50"],
      ["small-customer (x@small.com)", "new", "1", "0", "0", "0", "2", "$1.00"],
    ])

    minio_service = Project.create(name: "minio-service")
    minio_host = create_vm_host(location_id: Location::HETZNER_FSN1_ID)
    minio_cluster = MinioCluster.create(name: "minio-cluster", project_id: minio_service.id, location_id: minio_host.location_id, admin_user: "admin", admin_password: "dummy-password")
    minio_pool = MinioPool.create(cluster_id: minio_cluster.id, server_count: 1, drive_count: 1, storage_size_gib: 100, vm_size: "standard-2", start_index: 0)
    MinioServer.create(minio_pool_id: minio_pool.id, vm_id: create_vm(vm_host_id: minio_host.id, project_id: minio_service.id, name: "minio-vm").id, index: 0)

    reload.call
    expect(rows.call).to eq([
      [big_label, "new", "1", "1", "1", "1", "16", "$15.50"],
      ["small-customer (x@small.com)", "new", "1", "0", "0", "0", "2", "$1.00"],
      ["minio-service", "new", "1", "0", "0", "0", "2", "$0.00"],
    ])

    expect(page).to have_no_content("empty-customer")
    expect(page).to have_no_content("internal-service")
  end

  it "lists unpaid invoices by month with the current usage of their projects and supports charging them" do
    rows = -> { page.all(".unpaid-invoice-table tbody tr").map { it.all("td").map(&:text) } }

    click_link "Unpaid Invoices"
    expect(page.title).to eq "Ubicloud Admin - Unpaid Invoices"
    expect(page).to have_content("No data available")

    acme = Project.create(name: "acme")
    other = Project.create(name: "other")
    create_invoice = lambda do |project, number, month, cost, status: "unpaid", name: "ACME", email: "billing@acme.com", **extra|
      Invoice.create(project:, invoice_number: number, status:, begin_time: Time.utc(2026, month), end_time: Time.utc(2026, month + 1),
        content: {cost:, subtotal: cost, credit: 0, discount: 0, resources: [], billing_info: {name:, email:, country: "NL"}, **extra})
    end
    create_invoice.call(acme, "2609-acme", 9, 10.5)
    create_invoice.call(acme, "2608-acme", 8, 7)
    create_invoice.call(acme, "2607-acme", 7, 3, status: "paid")
    other_sep = create_invoice.call(other, "2609-other", 9, 1250, name: "Other", email: "billing@other.com", failed_charge_attempts: [Time.utc(2026, 10, 1), Time.utc(2026, 10, 3)])
    create_invoice.call(other, "2608-other", 8, 20, status: "paid")

    now = Time.now.utc.round
    month_begin = Time.utc(now.year, now.month)
    expect(Time).to receive(:now).and_return([now, month_begin + 3600].max).at_least(:once)
    vcpu_rate_id = BillingRate.from_resource_properties("VmVCpu", "standard", "hetzner-fsn1", false, BILLING_RATE_ACTIVE_AT)["id"]
    runner_rate_id = BillingRate.from_resource_properties("GitHubRunnerMinutes", "standard-2", "global")["id"]
    create_billing_record = lambda do |project, billing_rate_id, amount, span|
      BillingRecord.create(project_id: project.id, resource_id: Vm.generate_uuid, resource_name: "usage", billing_rate_id:, amount:, span: Sequel.pg_range(span))
    end
    create_billing_record.call(acme, vcpu_rate_id, 4, Time.now - 3600..)
    create_billing_record.call(acme, vcpu_rate_id, 8, (month_begin - 86400)...(month_begin + 3600))
    create_billing_record.call(acme, runner_rate_id, 1000, month_begin...(month_begin + 86400))
    create_billing_record.call(other, vcpu_rate_id, 4, (month_begin - 2 * 86400)...month_begin)

    visit "/unpaid-invoices"
    expect(page.all("#unpaid-invoices-search option").map(&:text)).to eq ["2026-09", "2026-08"]
    expect(page.all(".unpaid-invoice-table thead th").map(&:text)).to eq ["Invoice", "Name", "Email", "Amount", "Current Usage", "Unpaid Invoices", "Failed Charges", "Charge", "Final Reminder"]
    expect(rows.call).to eq [
      ["2609-other", "Other", "billing@other.com", "$1,250.00", "$0.00", "1", "2", "", ""],
      ["2609-acme", "ACME", "billing@acme.com", "$10.50", "$1.53", "2", "0", "", ""],
    ]

    select "2026-08", from: "Month"
    click_button "Search"
    expect(rows.call).to eq [["2608-acme", "ACME", "billing@acme.com", "$7.00", "$1.53", "2", "0", "", ""]]

    # A valid month without unpaid invoices shows no data
    visit "/unpaid-invoices?month=2026-07"
    expect(page.all("#unpaid-invoices-search option").map(&:text)).to eq ["2026-09", "2026-08", "2026-07"]
    expect(page).to have_select("Month", selected: "2026-07")
    expect(page).to have_content("No data available")

    # An invalid month falls back to the latest month with unpaid invoices
    visit "/unpaid-invoices?month=2026-13"
    expect(page).to have_select("Month", selected: "2026-09")
    expect(rows.call.map(&:first)).to eq ["2609-other", "2609-acme"]

    expect(Config).to receive(:stripe_secret_key).and_return(nil)
    within(".unpaid-invoice-table tbody tr:first-child") { click_button "Charge" }
    expect(page).to have_flash_notice("Invoice charged")
    expect(page.title).to eq "Ubicloud Admin - Invoice #{other_sep.ubid}"
  end

  it "sends a final reminder for an unpaid invoice and shows its deadline on the unpaid invoices page" do
    invoice = Invoice.create(project: Project.create(name: "acme"), invoice_number: "2611-acme", begin_time: Time.utc(2026, 11), end_time: Time.utc(2026, 12),
      content: {cost: 10.5, subtotal: 10.5, credit: 0, discount: 0, resources: [], billing_info: {name: "ACME", email: "billing@acme.com", country: "NL"}})
    path = "/model/Invoice/#{invoice.ubid}/send_final_reminder"

    visit "/unpaid-invoices"
    expect(Clog).to receive(:emit).with("Invoice final reminder sent", {invoice_final_reminder_sent: {ubid: invoice.ubid, admin: "admin"}}).and_call_original
    click_button "Send Final Reminder"
    expect(page).to have_flash_notice("Final reminder sent for 2611-acme")
    expect(page).to have_current_path("/unpaid-invoices?month=2026-11")
    deadline = invoice.reload.content["final_reminder_deadline"]
    expect(Time.new(deadline)).to be_within(60 * 60).of(Time.now + 48 * 60 * 60)
    expect(page.find(".unpaid-invoice-table tbody td:last-child").text).to eq "Deadline: #{deadline}"
    expect(Mail::TestMailer.deliveries.first.to).to eq ["billing@acme.com"]
    expect(Strand[invoice.id].prog).to eq "UnpaidInvoiceSuspension"

    # Action is unavailable once the final reminder is sent
    expect { visit path }.to raise_error(RuntimeError, "admin route not handled: #{path}")
  end

  it "lists completed prepayments from the Stripe payment link" do
    expect(Config).to receive(:stripe_secret_key).with(no_args).and_return("secret_key")

    sessions = [
      Stripe::StripeObject.construct_from(
        created: Time.utc(2026, 11, 10, 12, 34).to_i,
        payment_intent: "pi_prepay_1",
        customer: "cus_prepay_1",
        customer_details: {email: "first@example.com"},
        amount_total: 12_345,
        currency: "usd",
        payment_status: "paid",
      ),
      Stripe::StripeObject.construct_from(
        created: Time.utc(2026, 11, 11, 1, 2).to_i,
        payment_intent: "pi_prepay_2",
        customer: nil,
        customer_details: nil,
        amount_total: 1_000,
        currency: "usd",
        payment_status: "paid",
      ),
    ]
    checkout_sessions_service = instance_double(Stripe::Checkout::SessionService)
    expect(checkout_sessions_service).to receive(:list)
      .with({payment_link: "plink_1T1jl7KqCBxw0BKSFG3glmJG", status: "complete", limit: 100})
      .and_return(instance_double(Stripe::ListObject, auto_paging_each: sessions.each))
    expect(StripeClient).to receive(:checkout).with(no_args).and_return(instance_double(Stripe::CheckoutService, sessions: checkout_sessions_service))

    click_link "Prepayments"
    expect(page.title).to eq "Ubicloud Admin - Prepayments"
    expect(page).to have_content("Completed checkout sessions for the last 100 payments made through the selected Stripe payment link.")
    expect(page).to have_field("Payment Link ID", with: "plink_1T1jl7KqCBxw0BKSFG3glmJG")
    expect(page.all(".prepayment-table thead th").map(&:text)).to eq ["Created", "Payment Intent", "Customer", "Email", "Amount", "Currency", "Status"]
    expect(page.all(".prepayment-table tbody tr").map { it.all("td").map(&:text) }).to eq [
      ["2026-11-10 12:34", "pi_prepay_1", "cus_prepay_1", "first@example.com", "123.45", "USD", "paid"],
      ["2026-11-11 01:02", "pi_prepay_2", "", "", "10.00", "USD", "paid"],
    ]
  end

  it "allows changing the prepayment payment link" do
    expect(Config).to receive(:stripe_secret_key).with(no_args).twice.and_return("secret_key")

    empty_list = -> { instance_double(Stripe::ListObject, auto_paging_each: [].each) }
    checkout_sessions_service = instance_double(Stripe::Checkout::SessionService)
    expect(checkout_sessions_service).to receive(:list)
      .with({payment_link: "plink_1T1jl7KqCBxw0BKSFG3glmJG", status: "complete", limit: 100})
      .and_return(empty_list.call)
    expect(checkout_sessions_service).to receive(:list)
      .with({payment_link: "plink_custom", status: "complete", limit: 100})
      .and_return(empty_list.call)
    expect(StripeClient).to receive(:checkout).with(no_args).twice.and_return(instance_double(Stripe::CheckoutService, sessions: checkout_sessions_service))

    visit "/prepayments"
    fill_in "Payment Link ID", with: "plink_custom"
    click_button "Show Prepayments"

    expect(page).to have_field("Payment Link ID", with: "plink_custom")
    expect(page).to have_content("No data available")
  end

  it "shows an error when Stripe is not configured for prepayments" do
    expect(Config).to receive(:stripe_secret_key).with(no_args).and_return(nil).at_least(:once)

    visit "/prepayments"
    expect(page).to have_flash_error("Stripe is not configured")
    expect(page).to have_content("No data available")
  end

  it "shows an error when fetching prepayments fails" do
    expect(Config).to receive(:stripe_secret_key).with(no_args).and_return("secret_key")
    checkout_sessions_service = instance_double(Stripe::Checkout::SessionService)
    expect(checkout_sessions_service).to receive(:list)
      .with({payment_link: "plink_1T1jl7KqCBxw0BKSFG3glmJG", status: "complete", limit: 100})
      .and_raise(Stripe::StripeError.new("network down"))
    expect(StripeClient).to receive(:checkout).with(no_args).and_return(instance_double(Stripe::CheckoutService, sessions: checkout_sessions_service))

    visit "/prepayments"
    expect(page).to have_flash_error("Failed to fetch Stripe checkout sessions: network down")
  end

  it "shows accounts grouped by IP address, ordered by last account creation" do
    fraud1 = create_account("fraud1@ibi.com", with_project: false)
    fraud2 = create_account("fraud2@ibi.com", with_project: false)
    fraud3 = create_account("fraud3@ibi.com", with_project: false)
    other = create_account("other@ibi.com", with_project: false)
    alone = create_account("alone@ibi.com", with_project: false)

    fraud1.update(created_at: Time.now - 300, suspended_at: Time.now)
    fraud2.update(created_at: Time.now - 200)
    fraud3.update(created_at: Time.now - 100, suspended_at: Time.now)
    other.update(created_at: Time.now - 400)

    add_ip = ->(account, ip, message = "login", at: Sequel::CURRENT_TIMESTAMP) do
      DB[:account_authentication_audit_log].insert(account_id: account.id, message:, metadata: Sequel.pg_jsonb({"ip" => ip}), at:)
    end

    [fraud1, fraud2, fraud3].each { add_ip.call(it, "1.2.3.4", "create_account") }
    add_ip.call(fraud1, "1.2.3.4") # duplicate IP for same account is counted once
    add_ip.call(fraud1, "5.6.7.8")
    add_ip.call(other, "5.6.7.8")
    add_ip.call(alone, "9.9.9.9") # single account IPs are not shown
    add_ip.call(other, "1.2.3.4", "login", at: Time.now - 40 * 24 * 60 * 60) # older than the default 30 day window
    DB[:account_authentication_audit_log].insert(account_id: alone.id, message: "login", metadata: Sequel.pg_jsonb({}))

    rows = -> { page.all(".accounts-by-ip-table tbody tr").map { it.all("td").map(&:text) } }
    time = ->(account) { account.reload.created_at.strftime("%F %T") }

    click_link "Accounts by IP Address"
    expect(page.title).to eq "Ubicloud Admin - Accounts by IP Address"
    expect(page.all(".accounts-by-ip-table thead th").map(&:text)).to eq(
      ["IP", "Accounts", "Suspended Accounts", "First Account Created At", "Last Account Created At"],
    )
    expect(rows.call).to eq([
      ["1.2.3.4", "3", "2", time.call(fraud1), time.call(fraud3)],
      ["5.6.7.8", "2", "1", time.call(other), time.call(fraud1)],
    ])

    click_link "1.2.3.4"
    expect(page).to have_current_path("/accounts-by-ip/1.2.3.4?days=30")
    expect(page.title).to eq "Ubicloud Admin - Accounts for 1.2.3.4"
    expect(page.all(".accounts-for-ip-table thead th").map(&:text)).to eq(
      ["Account", "Name", "Email", "Created At", "Suspended At"],
    )
    expect(page.all(".accounts-for-ip-table tbody tr").map { it.all("td").map(&:text) }).to eq([
      [fraud3.ubid, "", fraud3.email, time.call(fraud3), fraud3.suspended_at.strftime("%F %T")],
      [fraud2.ubid, "", fraud2.email, time.call(fraud2), ""],
      [fraud1.ubid, "", fraud1.email, time.call(fraud1), fraud1.suspended_at.strftime("%F %T")],
    ])

    # The older log line of the other account is only in the wider day window.
    click_link "Back to Accounts by IP Address"
    fill_in "Days", with: "60"
    click_button "Show Accounts"
    click_link "1.2.3.4"
    expect(page.all(".accounts-for-ip-table tbody td:nth-child(3)").map(&:text)).to include(other.email)

    click_link "Authentication Audit Logs for this IP"
    expect(page.title).to eq "Ubicloud Admin - Authentication Audit Log"
    expect(page.all("#audit-log-search-results tbody td:nth-child(3)").map(&:text).uniq.sort).to eq([fraud1, fraud2, fraud3, other].map(&:ubid).sort)

    visit "/accounts-by-ip"
    fill_in "Days", with: "60"
    click_button "Show Accounts"
    expect(rows.call).to eq([
      ["1.2.3.4", "4", "2", time.call(other), time.call(fraud3)],
      ["5.6.7.8", "2", "1", time.call(other), time.call(fraud1)],
    ])

    visit "/accounts-by-ip"
    fill_in "Minimum Accounts", with: "3"
    click_button "Show Accounts"
    expect(rows.call).to eq([["1.2.3.4", "3", "2", time.call(fraud1), time.call(fraud3)]])

    DB[:account_authentication_audit_log].delete
    visit "/accounts-by-ip"
    expect(page).to have_no_css(".accounts-by-ip-table")
    expect(page).to have_content("No data available")
  end

  it "shows approximate table row counts" do
    click_link "Approximate Table Row Counts"
    expect(page.title).to eq "Ubicloud Admin - Approximate Table Row Counts"
    expect(page.all(".object-table thead th").map(&:text)).to eq(["Table", "Approximate Row Count"])

    rows = page.all(".object-table tbody tr").map { it.all("td").map(&:text) }
    expect(rows.map(&:first)).to eq DB.loose_counts("public").keys.map(&:to_s)
    expect(rows.map(&:last)).to all(match(/\A(-1|\d+)\z/))
  end

  describe "register oidc provider" do
    before do
      click_link "Register OIDC Provider"
    end

    it "registers an OIDC provider using the discovery configuration" do
      stub_request(:get, "https://example.com/.well-known/openid-configuration").to_return(status: 200, body: {
        issuer: "https://example.com/issuer",
        authorization_endpoint: "https://example.com/auth",
        token_endpoint: "https://example.com/tok",
        userinfo_endpoint: "https://example.com/ui",
        jwks_uri: "https://example.com/jw",
        code_challenge_methods_supported: ["S256"],
      }.to_json)

      expect(page.title).to eq "Ubicloud Admin - Register OIDC Provider"
      fill_in "Nickname", with: "TestOIDC"
      fill_in "Config URL", with: "https://example.com"
      fill_in "Client ID", with: "123"
      fill_in "Client Secret", with: "456"
      click_button "Register OIDC Provider"

      op = OidcProvider.first
      expect(page).to have_flash_notice("OidcProvider created")
      expect(page.title).to eq "Ubicloud Admin - OidcProvider #{op.ubid}"
      expect(%i[display_name url client_id client_secret authorization_endpoint token_endpoint userinfo_endpoint jwks_uri pkce_supported].map { op.public_send(it) }).to eq [
        "TestOIDC", "https://example.com/issuer", "123", "456", "/auth", "/tok", "/ui", "https://example.com/jw", true,
      ]
    end

    it "requires all fields" do
      fill_in "Nickname", with: "TestOIDC"
      fill_in "Config URL", with: "https://example.com"
      fill_in "Client ID", with: "123"
      expect { click_button "Register OIDC Provider" }.to raise_error(Roda::RodaPlugins::TypecastParams::Error, "empty string provided for parameter client_secret")
      expect(OidcProvider.count).to eq 0
    end
  end

  it "shows customer resources hosted on a VM host, resolving managed services to the customer" do
    vm_host = create_vm_host
    other_vm_host = create_vm_host
    customer = Project.create(name: "some-customer")
    service_project = Project.create(name: "internal-service")
    minio_service = Project.create(name: "minio-service")

    ac1 = create_account("a@someuser.com", with_project: false)
    ac2 = create_account("b@someuser.com", with_project: false)
    ac2.update(created_at: ac1.created_at + 100)

    DB[:access_tag].insert(project_id: customer.id, hyper_tag_id: ac1.id)
    DB[:access_tag].insert(project_id: customer.id, hyper_tag_id: ac2.id)
    customer_label = "some-customer (a@someuser.com)"

    # A VM on another host must never appear in this host's tables.
    create_vm(vm_host_id: other_vm_host.id, project_id: customer.id, name: "vm-in-another-host")

    reload = -> {
      visit "/model/VmHost/#{vm_host.ubid}"
      page.all("summary").each(&:click)
    }
    summary_rows = -> { page.all(".vm-host-customers-summary-table tbody tr").map { it.all("td").map(&:text) }.sort_by(&:first) }
    # Assert the identifying columns (customer, type, resource, vm), ordered by vm name.
    resource_rows = -> { page.all(".vm-host-resources-table tbody tr").map { it.all("td").map(&:text).first(4) }.sort_by(&:last) }

    # Before any VM is hosted: only the empty-state message, no tables.
    reload.call
    expect(page).to have_content("No customer resources are hosted on this host.")
    expect(page).to have_no_css(".vm-host-customers-summary-table")
    expect(page).to have_no_css(".vm-host-resources-table")

    # Plain customer VM, owned directly by the customer project.
    create_vm(vm_host_id: vm_host.id, project_id: customer.id, name: "customer-vm")
    reload.call
    expect(page.all(".vm-host-customers-summary-table thead th").map(&:text)).to eq(["Customer", "VMs", "PostgreSQL", "Kubernetes", "GitHub Runners", "Total"])
    expect(page.all(".vm-host-resources-table thead th").map(&:text)).to eq(["Customer", "Type", "Resource", "VM", "vCPUs", "Created At"])
    expect(summary_rows.call).to eq([[customer_label, "1", "0", "0", "0", "1"]])
    expect(resource_rows.call).to eq([[customer_label, "VM", "", "customer-vm"]])

    # PostgreSQL: the VM is owned by the service project but attributed to the
    # customer through the postgres resource.
    pg = create_postgres_resource(project: customer, location_id: vm_host.location_id)
    pg_vm = create_postgres_server(resource: pg).vm
    pg_vm.update(vm_host_id: vm_host.id, project_id: service_project.id)
    reload.call
    expect(summary_rows.call).to eq([[customer_label, "1", "1", "0", "0", "2"]])
    expect(resource_rows.call).to eq([
      [customer_label, "VM", "", "customer-vm"],
      [customer_label, "PostgreSQL", pg.name, pg_vm.name],
    ].sort_by(&:last))

    # Kubernetes: attributed to the customer through the cluster.
    k8s_ps = PrivateSubnet.create(name: "k8s-ps", project_id: customer.id, location_id: vm_host.location_id, net4: "10.1.0.0/26", net6: "fdfb::/64")
    cluster = KubernetesCluster.create(project_id: customer.id, name: "k8s-cluster", private_subnet_id: k8s_ps.id, location_id: vm_host.location_id, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first, target_node_size: "standard-2")
    KubernetesNode.create(kubernetes_cluster_id: cluster.id, vm_id: create_vm(vm_host_id: vm_host.id, project_id: service_project.id, name: "k8s-node-vm").id)
    reload.call
    expect(summary_rows.call).to eq([[customer_label, "1", "1", "1", "0", "3"]])
    expect(resource_rows.call).to eq([
      [customer_label, "VM", "", "customer-vm"],
      [customer_label, "PostgreSQL", pg.name, pg_vm.name],
      [customer_label, "Kubernetes", "k8s-cluster", "k8s-node-vm"],
    ].sort_by(&:last))

    # GitHub runner: attributed to the customer through the installation.
    installation = GithubInstallation.create(installation_id: 99, name: "gh-org", type: "Organization", project_id: customer.id)
    gh_vm = create_vm(vm_host_id: vm_host.id, project_id: service_project.id, name: "gh-runner-vm")
    GithubRunner.create(vm_id: gh_vm.id, location_id: gh_vm.location_id, repository_name: "repo", label: "ubicloud", installation_id: installation.id)
    reload.call
    expect(summary_rows.call).to eq([[customer_label, "1", "1", "1", "1", "4"]])
    expect(resource_rows.call).to eq([
      [customer_label, "VM", "", "customer-vm"],
      [customer_label, "PostgreSQL", pg.name, pg_vm.name],
      [customer_label, "Kubernetes", "k8s-cluster", "k8s-node-vm"],
      [customer_label, "GitHub Runner", "gh-org", "gh-runner-vm"],
    ].sort_by(&:last))

    # Minio server: the VM is owned by the internal Minio service project and is
    # not mapped to a customer, so it appears under the service project with no
    # email.
    minio_cluster = MinioCluster.create(name: "minio-cluster", project_id: minio_service.id, location_id: vm_host.location_id, admin_user: "admin", admin_password: "dummy-password")
    minio_pool = MinioPool.create(cluster_id: minio_cluster.id, server_count: 1, drive_count: 1, storage_size_gib: 100, vm_size: "standard-2", start_index: 0)
    MinioServer.create(minio_pool_id: minio_pool.id, vm_id: create_vm(vm_host_id: vm_host.id, project_id: minio_service.id, name: "minio-vm").id, index: 0)
    reload.call
    expect(summary_rows.call).to eq([
      ["minio-service", "1", "0", "0", "0", "1"],
      [customer_label, "1", "1", "1", "1", "4"],
    ])
    expect(resource_rows.call).to eq([
      [customer_label, "VM", "", "customer-vm"],
      ["minio-service", "VM", "", "minio-vm"],
      [customer_label, "PostgreSQL", pg.name, pg_vm.name],
      [customer_label, "Kubernetes", "k8s-cluster", "k8s-node-vm"],
      [customer_label, "GitHub Runner", "gh-org", "gh-runner-vm"],
    ].sort_by(&:last))

    expect(page).to have_no_content("internal-service")
    expect(page).to have_no_content("vm-in-another-host")
  end

  it "shows inventory and host provider details on VmHost page" do
    vm_host = create_vm_host

    visit "/model/VmHost/#{vm_host.ubid}"
    expect(page).to have_css("summary", text: "Inventory")
    expect(page).to have_no_css(".vm-host-inventory-table")
    page.all("summary").each(&:click)
    expect(page).to have_content("No data available for Inventory table")

    inventory = VmHostInventory.create do
      it.id = vm_host.id
      it.server_model = "AX102"
      it.cpu = "AMD Ryzen 9 7950X3D"
      it.memory = "128GB"
      it.storage = "2x 1.92TB NVMe SSD"
      it.uplink = "1Gbps"
      it.monthly_price = 109.9
      it.currency = "EUR"
    end
    page.refresh
    page.all("summary").each(&:click)
    expect(page.all(".vm-host-inventory-table thead th").map(&:text)).to eq(["Column", "Value"])
    expect(page.all(".vm-host-inventory-table tbody tr").map { it.all("td").map(&:text) }.to_h).to eq({
      "updated_at" => inventory.updated_at.strftime("%F %T"),
      "server_model" => "AX102",
      "cpu" => "AMD Ryzen 9 7950X3D",
      "memory" => "128GB",
      "storage" => "2x 1.92TB NVMe SSD",
      "uplink" => "1Gbps",
      "gpu" => "",
      "monthly_price" => "109.90",
      "currency" => "EUR",
    })

    # With a provider, the table is titled after it.
    HostProvider.create do
      it.id = vm_host.id
      it.server_identifier = "123"
      it.provider_name = HostProvider::HETZNER_PROVIDER_NAME
    end
    page.refresh
    expect(page).to have_css("summary", text: "Provider hetzner #123")
    expect(page).to have_no_css("summary", text: "Inventory")
  end

  it "renders the customer summary when customers have equal resource totals" do
    vm_host = create_vm_host
    c1 = Project.create(name: "customer-b")
    c2 = Project.create(name: "customer-c")
    c3 = Project.create(name: "customer-a")
    create_vm(vm_host_id: vm_host.id, project_id: c1.id, name: "vm-one")
    create_vm(vm_host_id: vm_host.id, project_id: c2.id, name: "vm-two")
    create_vm(vm_host_id: vm_host.id, project_id: c3.id, name: "vm-three")

    visit "/model/VmHost/#{vm_host.ubid}"
    page.all("summary").each(&:click)
    summary = page.all(".vm-host-customers-summary-table tbody tr").map { it.all("td").map(&:text) }.sort_by(&:first)
    expect(summary).to eq([
      ["customer-a", "1", "0", "0", "0", "1"],
      ["customer-b", "1", "0", "0", "0", "1"],
      ["customer-c", "1", "0", "0", "0", "1"],
    ])
  end
end

# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../fake_oidc_app"
require "jwt"

RSpec.describe CloverAdmin, "OIDC login" do
  let(:fake_oidc) { FakeOidcApp::APP }

  let(:oidc_provider) do
    OidcProvider.create(
      display_name: "TestOIDC",
      client_id: "client_id_test",
      client_secret: "client_secret_test",
      url: "http://www.example.com",
      authorization_endpoint: "/fake_oidc/authorize",
      token_endpoint: "/fake_oidc/token",
      userinfo_endpoint: "/fake_oidc/userinfo",
      jwks_uri: "http://www.example.com/fake_oidc/jwks",
      groups_claim: "groups",
    )
  end

  before do
    OmniAuth.config.logger = Logger.new(IO::NULL)
    OmniAuth.config.test_mode = false
    Capybara.app = fake_oidc
    fake_oidc.last_nonce = nil
    allow(Config).to receive_messages(clover_admin_oidc_provider_id: oidc_provider.id, clover_admin_oidc_groups: ["admins"])
  end

  after do
    OmniAuth.config.test_mode = true
    Capybara.app = RACK_TEST_APP
  end

  def stub_token_endpoint(email: "user@example.com", groups: ["admins"])
    stub_request(:post, "http://www.example.com/fake_oidc/token").to_return do
      time = Time.now.to_i
      payload = {iss: "http://www.example.com", aud: "client_id_test", sub: "oidc_sub_123", email:, groups:, nonce: fake_oidc.last_nonce, iat: time, exp: time + 3600}
      id_token = JWT.encode(payload.compact.transform_keys(&:to_s), nil, "none")
      {status: 200, body: {access_token: "access_tok", token_type: "bearer", expires_in: 3600, id_token:}.to_json, headers: {"Content-Type" => "application/json"}}
    end
  end

  def oidc_login
    visit "/"
    click_button "Login with TestOIDC"
  end

  it "creates an admin account for a member of an allowed group without requiring WebAuthn" do
    stub_token_endpoint
    oidc_login
    expect(page.title).to eq "Ubicloud Admin"
    expect(DB[:admin_account].select_map(:login)).to eq ["user@example.com"]
    expect(DB[:admin_account_identities].select_map([:provider, :uid])).to eq [[oidc_provider.ubid, "oidc_sub_123"]]
    expect(DB[:admin_account_authentication_audit_log].select_map(:message)).to eq ["omniauth_create_account", "login"]

    click_button "Logout"
    oidc_login
    expect(page.title).to eq "Ubicloud Admin"
    expect(DB[:admin_account].count).to eq 1
    expect(DB[:admin_account_identities].count).to eq 1
  end

  it "rejects a user outside the allowed groups" do
    stub_token_endpoint(groups: ["others"])
    expect(Clog).to receive(:emit).with("OIDC groups found in token", anything).and_call_original
    expect(Clog).to receive(:emit).with("Admin OIDC login rejected", {admin_oidc_login_rejected: {email: "user@example.com", groups: ["others"]}}).and_call_original
    oidc_login
    expect(page).to have_flash_error("Your account is not allowed to access the admin site")
    expect(DB[:admin_account].count).to eq 0
  end

  it "rejects a user without an email address" do
    stub_token_endpoint(email: nil)
    stub_request(:get, "http://www.example.com/fake_oidc/userinfo").to_return(
      status: 200, body: {sub: "oidc_sub_123"}.to_json, headers: {"Content-Type" => "application/json"},
    )
    oidc_login
    expect(page).to have_flash_error("Your account is not allowed to access the admin site")
    expect(DB[:admin_account].count).to eq 0
  end

  context "with viewer groups" do
    before do
      allow(Config).to receive(:clover_admin_oidc_viewer_groups).and_return(["viewers"])
    end

    let(:strand) { Strand.create(prog: "Test", label: "hop_entry", schedule: Time.now + 10) }

    def show_strand
      fill_in "UBID, UUID, or prefix:term", with: strand.ubid
      click_button "Show Object"
      expect(page.title).to eq "Ubicloud Admin - Strand #{strand.ubid}"
    end

    it "lets a viewer browse and change the theme but not run actions" do
      stub_token_endpoint(groups: ["viewers"])
      oidc_login
      show_strand
      click_button "Schedule Strand to Run Immediately"
      expect(page.status_code).to eq 403
      expect(page.title).to eq "Ubicloud Admin - Read-only admin accounts cannot make changes"
      expect(strand.reload.schedule).to be > Time.now

      visit "/"
      click_button "Dark"
      expect(page.title).to eq "Ubicloud Admin"
      expect(page).to have_css("form.current[action='/theme/dark']")
    end

    it "gives full access to a member of both admin and viewer groups" do
      stub_token_endpoint(groups: ["viewers", "admins"])
      oidc_login
      show_strand
      click_button "Schedule Strand to Run Immediately"
      expect(page).to have_flash_notice("Scheduled strand to run immediately")
    end
  end

  it "does not start a login when the provider no longer exists" do
    visit "/"
    oidc_provider.destroy
    click_button "Login with TestOIDC"
    expect(page).to have_current_path("/login")
    expect(fake_oidc.last_nonce).to be_nil
  end
end

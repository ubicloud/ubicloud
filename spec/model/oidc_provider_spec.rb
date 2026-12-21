# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe OidcProvider do
  let(:registration_body) do
    {
      issuer: "https://host/issuer",
      authorization_endpoint: "https://host/auth",
      token_endpoint: "https://host/tok",
      userinfo_endpoint: "https://host/ui",
      jwks_uri: "https://host/jw",
    }.to_json
  end

  it ".name_for_ubid returns the name for the provider, if there is one" do
    expect(described_class.name_for_ubid(described_class.generate_ubid.to_s)).to be_nil
    provider = described_class.create(
      display_name: "TestOIDC",
      client_id: "123",
      client_secret: "456",
      url: "http://example.com",
      authorization_endpoint: "/auth",
      token_endpoint: "/tok",
      userinfo_endpoint: "/ui",
      jwks_uri: "https://host/jw",
    )
    expect(described_class.name_for_ubid(provider.ubid)).to eq "TestOIDC"
  end

  it "#callback_url uses the admin site for the admin site provider" do
    provider = described_class.create(
      display_name: "TestOIDC",
      client_id: "123",
      client_secret: "456",
      url: "http://example.com",
      authorization_endpoint: "/auth",
      token_endpoint: "/tok",
      userinfo_endpoint: "/ui",
      jwks_uri: "https://host/jw",
    )
    expect(Config).to receive(:clover_admin_oidc_provider_id).and_return(provider.id)
    expect(provider.callback_url).to eq "#{Config.admin_url}/auth/#{provider.ubid}/callback"
  end

  it ".register registers a new provider with given client_id and client_secret" do
    stub_request(:get, "https://example.com/.well-known/openid-configuration").to_return(status: 200, body: registration_body)
    %w[https://example.com/.well-known/openid-configuration https://example.com].each do |url|
      oidc_provider = described_class.register("Test", url, client_id: "123", client_secret: "456")
      expect(oidc_provider.url).to eq "https://host/issuer"
      expect(oidc_provider.client_id).to eq "123"
      expect(oidc_provider.client_secret).to eq "456"
      expect(oidc_provider.authorization_endpoint).to eq "/auth"
      expect(oidc_provider.token_endpoint).to eq "/tok"
      expect(oidc_provider.userinfo_endpoint).to eq "/ui"
      expect(oidc_provider.jwks_uri).to eq "https://host/jw"
      expect(oidc_provider.registration_client_uri).to be_nil
      expect(oidc_provider.registration_access_token).to be_nil
    end
    expect(described_class.count).to eq 2
  end

  it ".discovery_attributes returns the column values without creating a row" do
    stub_request(:get, "https://example.com/.well-known/openid-configuration").to_return(status: 200, body: registration_body)
    attrs = described_class.discovery_attributes("Test", "https://example.com", client_id: "123", client_secret: "456")
    expect(attrs).to eq(
      display_name: "Test",
      url: "https://host/issuer",
      client_id: "123",
      client_secret: "456",
      authorization_endpoint: "/auth",
      token_endpoint: "/tok",
      userinfo_endpoint: "/ui",
      jwks_uri: "https://host/jw",
      group_prefix: nil,
      pkce_supported: false,
    )
    expect(described_class.count).to eq 0
  end

  it ".discovery_attributes detects S256 PKCE support from the discovery document" do
    body = JSON.parse(registration_body).merge("code_challenge_methods_supported" => ["plain", "S256"]).to_json
    stub_request(:get, "https://example.com/.well-known/openid-configuration").to_return(status: 200, body:)
    attrs = described_class.discovery_attributes("Test", "https://example.com", client_id: "123", client_secret: "456")
    expect(attrs[:pkce_supported]).to be true
  end
end

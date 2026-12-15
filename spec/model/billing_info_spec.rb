# frozen_string_literal: true

require "stripe"
require_relative "spec_helper"

RSpec.describe BillingInfo do
  subject(:billing_info) { described_class.create(stripe_id: "cs_1234567890") }

  let(:customers_service) { instance_double(Stripe::CustomerService) }

  before do
    allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
    allow(StripeClient).to receive(:customers).and_return(customers_service)
  end

  it "return Stripe Data if Stripe enabled" do
    expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"line1" => "123 Main St"}, "metadata" => {}})
    expect(billing_info.stripe_data["name"]).to eq("John Doe")
    expect(billing_info.stripe_data["address"]).to eq("123 Main St")
  end

  it "not return Stripe Data if Stripe not enabled" do
    expect(Config).to receive(:stripe_secret_key).and_return(nil)
    expect(customers_service).not_to receive(:retrieve)
    expect(billing_info.stripe_data).to be_nil
  end

  it "only allows issuers in the invoice issuers file as invoice_from" do
    billing_info.update(invoice_from: "bv")
    expect { billing_info.update(invoice_from: "gmbh") }.to raise_error(Sequel::ValidationFailed, /invoice_from is not in range or set/)

    expect(InvoiceRules).to receive(:issuers).and_return({"issuers" => {"gmbh" => {}}}).at_least(:once)
    billing_info.update(invoice_from: "gmbh")
    expect(billing_info.reload.invoice_from).to eq("gmbh")
  end

  describe ".has_address?" do
    it "returns true when Stripe customer has address" do
      expect(customers_service).to receive(:retrieve).and_return({"address" => {"line1" => "Some Rd", "country" => "US"}, "metadata" => {}})
      expect(billing_info.has_address?).to be true
    end

    it "returns false when Stripe customer has no address" do
      expect(customers_service).to receive(:retrieve).and_return({})
      expect(billing_info.has_address?).to be false
    end

    it "returns false when Stripe customer is nil" do
      expect(customers_service).to receive(:retrieve).and_return(nil)
      expect(billing_info.has_address?).to be false
    end
  end

  describe ".in_eu_vat?" do
    it "returns true for a country in the EU VAT area" do
      expect(customers_service).to receive(:retrieve).and_return({"address" => {"country" => "ES"}, "metadata" => {}})
      expect(billing_info.in_eu_vat?).to be true
    end

    it "returns false for a country outside the EU VAT area" do
      expect(customers_service).to receive(:retrieve).and_return({"address" => {"country" => "US"}, "metadata" => {}})
      expect(billing_info.in_eu_vat?).to be false
    end

    it "returns false without a country" do
      expect(customers_service).to receive(:retrieve).and_return({"metadata" => {}})
      expect(billing_info.in_eu_vat?).to be false
    end
  end

  it "returns the customer email from Stripe data" do
    expect(customers_service).to receive(:retrieve).and_return({"email" => "customer@example.com", "metadata" => {}})
    expect(billing_info.email).to eq("customer@example.com")
  end

  it "returns nil when Stripe data is nil" do
    expect(customers_service).to receive(:retrieve).and_return(nil)
    2.times { expect(billing_info.email).to be_nil }
  end

  it "delete Stripe customer if Stripe enabled" do
    expect(customers_service).to receive(:delete).with("cs_1234567890")

    billing_info.destroy
  end

  it "not delete Stripe customer if Stripe not enabled" do
    expect(Config).to receive(:stripe_secret_key).and_return(nil)
    expect(customers_service).not_to receive(:delete)

    billing_info.destroy
  end

  describe ".validate_vat" do
    it "returns true if VAT number is valid" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/123123").to_return(status: 200, body: {userError: "VALID"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "NL", "tax_id" => "123123"}).at_least(:once)
      expect(billing_info.validate_vat).to be true
    end

    it "returns false if VAT number is invalid" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/123123").to_return(status: 200, body: {userError: "INVALID"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "NL", "tax_id" => "123123"}).at_least(:once)
      expect(billing_info.validate_vat).to be false
    end

    it "returns nil if VAT number cannot be determined" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/123123").to_return(status: 200, body: {userError: "MS_UNAVAILABLE"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "NL", "tax_id" => "123123"}).at_least(:once)
      expect(billing_info.validate_vat).to be_nil
    end

    it "returns nil if request is rate limited" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/123123").to_return(status: 200, body: {userError: "MS_MAX_CONCURRENT_REQ"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "NL", "tax_id" => "123123"}).at_least(:once)
      expect(billing_info.validate_vat).to be_nil
    end

    it "converts country code to VAT code for Greece" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/EL/vat/123123").to_return(status: 200, body: {userError: "VALID"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "GR", "tax_id" => "123123"}).at_least(:once)
      expect(billing_info.validate_vat).to be true
    end

    it "fails if unexpected error code received" do
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/123123").to_return(status: 200, body: {userError: "OTHER_ERROR"}.to_json)
      expect(billing_info).to receive(:stripe_data).and_return({"country" => "NL", "tax_id" => "123123"}).at_least(:once)
      expect { billing_info.validate_vat }.to raise_error("Unexpected response from VAT service: OTHER_ERROR")
    end

    it "escapes the VAT number in the request path" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"address" => {"country" => "NL"}, "metadata" => {"tax_id" => "NL 123/../x?a=1"}})
      stub_request(:get, "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/NL/vat/NL%20123%2F..%2Fx%3Fa%3D1").to_return(status: 200, body: {userError: "INVALID_INPUT"}.to_json)
      expect(billing_info.validate_vat).to be false
    end
  end
end

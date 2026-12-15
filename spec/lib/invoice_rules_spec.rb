# frozen_string_literal: true

RSpec.describe InvoiceRules do
  def billing_info(country, tax_id: "", valid_vat: nil)
    bi = BillingInfo.new(valid_vat:)
    expect(bi).to receive(:stripe_data).and_return({"country" => country, "tax_id" => tax_id}).at_least(:once)
    bi
  end

  it "uses the issuers in the default issuers file" do
    expect(described_class.issuers).to eq(YAML.load_file("config/invoice_issuers.yml"))
    expect(described_class.invoice_from(nil, false)).to eq("inc")
    expect(described_class.invoice_from(nil, true)).to eq("bv")
    expect(described_class.bank_transfer_info("inc", true)).to eq(described_class.bank_transfer_info("inc", false))
  end

  it "fails for an unknown issuer" do
    expect { described_class.issuer_info("unknown") }.to raise_error(KeyError)
  end

  describe "with a German EU issuer" do
    before do
      expect(described_class).to receive(:issuers).and_return({
        "default_issuer" => "gmbh",
        "eu_issuer" => "gmbh",
        "issuers" => {
          "gmbh" => {
            "info" => {"name" => "Example GmbH"},
            "vat" => {"home_country" => "DE", "home_country_name" => "Germany", "home_rate" => 19},
          },
        },
      }).at_least(:once)
    end

    it "issues all invoices from that issuer" do
      expect(described_class.invoice_from(nil, false)).to eq("gmbh")
      expect(described_class.invoice_from(billing_info("NL"), false)).to eq("gmbh")
      expect(described_class.issuer_info("gmbh")).to eq({name: "Example GmbH"})
      expect(described_class.bank_transfer_info("gmbh", false)).to be_nil
    end

    it "charges the home rate in Germany, even with a validated VAT ID" do
      bi = billing_info("DE", tax_id: "DE123", valid_vat: true)
      expect(described_class.vat_info(bi, invoice_from: "gmbh", cost: 100)).to eq({rate: 19, reversed: false, eur_rate: nil})
      expect(described_class.home_country_vat(bi.country)["home_country_name"]).to eq("Germany")
    end

    it "uses reverse charge for a validated Dutch VAT ID" do
      bi = billing_info("NL", tax_id: "NL123", valid_vat: true)
      expect(described_class.vat_info(bi, invoice_from: "gmbh", cost: 100)).to eq({rate: 0, reversed: true})
      expect(described_class.home_country_vat(bi.country)).to be_nil
    end
  end

  it "charges no VAT if the EU issuer has no VAT settings" do
    expect(described_class).to receive(:issuers).and_return({"default_issuer" => "ltd", "eu_issuer" => "ltd", "issuers" => {"ltd" => {"info" => {"name" => "Example Ltd"}}}}).at_least(:once)
    bi = billing_info("NL")
    expect(described_class.vat_info(bi, invoice_from: "ltd", cost: 100)).to be_nil
    expect(described_class.home_country_vat(bi.country)).to be_nil
  end
end

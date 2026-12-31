# frozen_string_literal: true

require "yaml"

module InvoiceRules
  ISSUERS = YAML.load_file(Config.invoice_issuers_file).freeze

  def self.issuers
    ISSUERS
  end

  module_function

  def billing_info_content(bi)
    bi&.stripe_data&.merge({
      "id" => bi.id,
      "ubid" => bi.ubid,
      "in_eu_vat" => bi.in_eu_vat?,
    })
  end

  def invoice_from(bi, eur_invoice)
    bi&.invoice_from || InvoiceRules.issuers.fetch((bi&.in_eu_vat? || eur_invoice) ? "eu_issuer" : "default_issuer")
  end

  def issuer(invoice_from)
    InvoiceRules.issuers.fetch("issuers").fetch(invoice_from)
  end

  def issuer_info(invoice_from)
    issuer(invoice_from).fetch("info").transform_keys(&:to_sym)
  end

  def bank_transfer_info(invoice_from, eur_invoice)
    return unless (bank_transfer = issuer(invoice_from)["bank_transfer"])

    (eur_invoice && bank_transfer["eur"]) || bank_transfer.fetch("usd")
  end

  # The VAT settings of the EU issuer, if it charges customers in the given
  # country its home rate regardless of their VAT ID.
  def home_country_vat(country)
    vat = issuer(InvoiceRules.issuers.fetch("eu_issuer"))["vat"]
    vat if vat && vat.fetch("home_country") == country.alpha2
  end

  def reverse_charge_tax_id?(bi, invoice_from)
    (tax_id = bi.stripe_data["tax_id"]) && !tax_id.empty? && bi.country.alpha2 != issuer(invoice_from).fetch("vat").fetch("home_country")
  end

  def vat_info(bi, invoice_from:, cost:, eur_rate: nil)
    if bi&.in_eu_vat? && (vat = issuer(invoice_from)["vat"]) && cost >= Config.minimum_invoice_charge_threshold
      if reverse_charge_tax_id?(bi, invoice_from) && bi.valid_vat == true
        {rate: 0, reversed: true}
      else
        {rate: Config.annual_non_dutch_eu_sales_exceed_threshold ? bi.country.vat_rates["standard"] : vat.fetch("home_rate"), reversed: false, eur_rate:}
      end
    end
  end
end

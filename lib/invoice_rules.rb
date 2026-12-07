# frozen_string_literal: true

module InvoiceRules
  module_function

  def billing_info_content(bi)
    bi&.stripe_data&.merge({
      "id" => bi.id,
      "ubid" => bi.ubid,
      "in_eu_vat" => bi.in_eu_vat?,
    })
  end

  def invoice_from(bi, eur_invoice)
    bi&.invoice_from || ((bi&.in_eu_vat? || eur_invoice) ? "bv" : "inc")
  end

  def issuer_info(invoice_from)
    if invoice_from == "bv"
      {
        name: "Ubicloud B.V.",
        address: "Turfschip 267",
        country: "NL",
        city: "Amstelveen",
        postal_code: "1186 XK",
        tax_id: "NL864651442B01",
        trade_id: "88492729",
        in_eu_vat: true,
      }
    else
      {
        name: "Ubicloud Inc.",
        address: "310 Santa Ana Avenue",
        country: "US",
        city: "San Francisco",
        state: "CA",
        postal_code: "94127",
      }
    end
  end

  def bank_transfer_info(invoice_from, eur_invoice)
    if invoice_from == "bv"
      info = {
        "Beneficiary" => "Ubicloud B.V.",
        "IBAN" => "NL30REVO6759811127",
        "BIC" => "REVONL22",
        "Beneficiary address" => "Turfschip, 267, 1186XK, Amstelveen, Netherlands",
        "Bank/Payment institution" => "Revolut Bank UAB",
        "Bank address" => "Barbara Strozzilaan 201, 1083 HN, Amsterdam, Netherlands",
      }
      info["Intermediary BIC"] = "CHASGB2L" unless eur_invoice
      info
    else
      {
        "Beneficiary" => "Ubicloud Inc.",
        "Beneficiary address" => "310 Santa Ana Ave, San Francisco, CA 94127",
        "ABA/Routing number" => "121145349",
        "Account number" => "974842159957503",
        "Bank/Payment institution" => "Column NA - Brex",
        "Bank address" => "1 Letterman Drive Building A, Suite A4-700, San Francisco, CA 94129",
      }
    end
  end

  def reverse_charge_tax_id?(bi)
    (tax_id = bi.stripe_data["tax_id"]) && !tax_id.empty? && bi.country.alpha2 != "NL"
  end

  def vat_info(bi, invoice_from:, cost:, eur_rate: nil)
    if bi&.in_eu_vat? && invoice_from != "inc" && cost >= Config.minimum_invoice_charge_threshold
      if reverse_charge_tax_id?(bi) && bi.valid_vat == true
        {rate: 0, reversed: true}
      else
        {rate: Config.annual_non_dutch_eu_sales_exceed_threshold ? bi.country.vat_rates["standard"] : 21, reversed: false, eur_rate:}
      end
    end
  end
end

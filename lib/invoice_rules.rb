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

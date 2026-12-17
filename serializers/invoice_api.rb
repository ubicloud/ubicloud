# frozen_string_literal: true

class Serializers::InvoiceApi < Serializers::Base
  def self.serialize_internal(inv, options = {}.freeze)
    content = inv.content
    h = {
      status: inv.status,
      begin_time: inv.begin_time.utc.iso8601,
      end_time: inv.end_time.utc.iso8601,
      subtotal: content["subtotal"],
      discount: content["discount"],
      credit: content["credit"],
      tax: content.dig("vat_info", "amount") || 0,
      total: content["cost"],
      charge_currency: inv.charge_currency,
      charge_amount_cents: inv.charge_amount_cents,
    }

    if inv.id
      h[:id] = inv.ubid
      h[:invoice_number] = inv.invoice_number
    end

    if options[:detailed]
      h[:items] = content["resources"].flat_map do |resource|
        resource["line_items"].map do |line_item|
          {
            resource_id: UBID.to_ubid(resource["resource_id"]),
            resource_name: resource["resource_name"],
            location: line_item["location"],
            resource_type: line_item["resource_type"],
            resource_family: line_item["resource_family"],
            description: line_item["description"],
            amount: line_item["amount"],
            duration: line_item["duration"].to_i,
            cost: line_item["cost"],
          }
        end
      end
    end

    h
  end
end

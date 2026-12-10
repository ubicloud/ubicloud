# frozen_string_literal: true

class UbiCli
  on("bi", "show-invoice") do
    desc "Show details for an invoice"

    banner "ubi bi show-invoice (invoice-id | current)"

    help_example "ubi bi show-invoice current    # This month's usage so far"

    args 1

    run do |ref, _, cmd|
      invoice = if ref == "current"
        sdk.invoice.current
      else
        raise Rodish::CommandFailure.new("invalid invoice id format", cmd) unless sdk.invoice.id_regexp.match?(ref)
        sdk.invoice.new(id: ref)
      end
      items = invoice.items

      body = []
      each_with_dashed(%i[id invoice_number status begin_time end_time subtotal discount credit tax total charge_currency charge_amount_cents projected_total]) do |key, display_key|
        body << display_key << ": " << invoice[key].to_s << "\n"
      end
      body << "items:\n"
      items.each_with_index do |item, i|
        body << "  " << (i + 1).to_s << ": " << item.values_at(:resource_id, :resource_name, :location, :resource_type, :resource_family, :description, :amount, :duration, :cost).join("  ") << "\n"
      end

      response(body)
    end
  end
end

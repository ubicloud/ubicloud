# frozen_string_literal: true

class UbiCli
  on("bi", "list-invoices") do
    desc "List invoices"

    key = :bi_list_invoices

    options("ubi bi list-invoices [options]", key:) do
      on("-N", "--no-headers", "do not show headers")
    end

    run do |opts|
      opts = opts[key]
      items = sdk.invoice.list
      response(format_rows(%i[id invoice_number status begin_time end_time total], items, headers: opts[:"no-headers"] != false))
    end
  end
end

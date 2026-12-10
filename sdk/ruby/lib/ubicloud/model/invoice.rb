# frozen_string_literal: true

module Ubicloud
  class Invoice < BaseModel
    extend BaseList

    set_prefix "1v"

    set_fragment "billing/invoice"

    set_columns :id, :invoice_number, :status, :begin_time, :end_time, :subtotal, :discount, :credit, :tax, :total, :charge_currency, :charge_amount_cents, :items

    set_direct_columns :projected_total

    # Return the current invoice for the project.
    def self.current(adapter)
      new(adapter, {id: nil, invoice_number: nil}.merge!(adapter.get("#{fragment}/current")))
    end

    def initialize(adapter, values)
      @adapter = adapter
      @values = values
    end

    private

    # The path to use for invoices.
    def _path
      "#{self.class.fragment}/#{id}"
    end
  end
end

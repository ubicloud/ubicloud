# frozen_string_literal: true

require_relative "../model"
require "aws-sdk-s3"
require "countries"
require "prawn"
require "prawn/table"

class Invoice < Sequel::Model
  unrestrict_primary_key

  many_to_one :project

  plugin ResourceMethods

  include InvoiceRules

  alias_method :admin_label, :invoice_number

  def serialized
    if content["invoice_version"] == 2
      Serializers::InvoiceV2.serialize(self)
    else
      Serializers::InvoiceV1.serialize(self)
    end
  end

  def path_id
    id ? ubid : "current"
  end

  def path
    "/invoice/#{path_id}"
  end

  def filename
    "Ubicloud-#{begin_time.utc.strftime("%Y-%m")}-#{invoice_number}.pdf"
  end

  %i[subtotal cost].each do |meth|
    str = meth.to_s
    define_method(meth) { content[str] }
  end

  def usd_to_eur_rate
    content["usd_to_eur_rate"]
  end

  def total_humanized(cost: self.cost)
    "%s%0.02f" % [usd_to_eur_rate ? "€" : "$", charge_amount_cents(cost:) / 100.0]
  end

  def charge_currency
    usd_to_eur_rate ? "eur" : "usd"
  end

  def charge_amount_cents(cost: self.cost)
    amount = cost.to_f
    if (rate = usd_to_eur_rate)
      amount *= rate
    end
    (amount.round(2) * 100).round
  end

  def payable?
    cost > 0 && status == "unpaid" && ubid != "current"
  end

  def blob_key
    group = if status == "below_minimum_threshold"
      "below_minimum_threshold"
    elsif content.dig("vat_info", "reversed")
      "eu_vat_reversed"
    else
      country = ISO3166::Country.new(content.dig("billing_info", "country"))
      if country.alpha2 == "NL"
        "nl"
      elsif country.in_eu_vat?
        "eu"
      else
        "non_eu"
      end
    end
    "#{begin_time.utc.strftime("%Y/%m")}/#{group}/#{filename}"
  end

  def after_destroy
    super
    delete_pdf
  end

  def delete_pdf
    Invoice.blob_storage_client.delete_object(bucket: Config.invoices_bucket_name, key: blob_key)
  rescue Aws::S3::Errors::NoSuchKey
  end

  def name
    begin_time.utc.strftime("%B %Y")
  end

  class ReissueError < StandardError; end

  def reissuable?
    issued_at = created_at.getutc
    (status == "paid" || status == "unpaid") && Time.now < Time.utc(issued_at.year, issued_at.month, 11)
  end

  def reissue_content
    fail ReissueError, "Only paid or unpaid invoices can be reissued, until the 10th of the month they were issued in" unless reissuable?

    bi = project.billing_info
    unless (billing_info = billing_info_content(bi))
      fail ReissueError, "Project has no billing info"
    end

    vat_info = content["vat_info"]
    old_treatment = vat_treatment(vat_info)
    cost_before_vat = (old_treatment == "VAT") ? (cost - vat_info["amount"]).round(3) : cost
    invoice_from = invoice_from(bi, usd_to_eur_rate)
    new_vat_info = vat_info(bi, invoice_from:, cost: cost_before_vat)&.transform_keys!(&:to_s)
    new_treatment = vat_treatment(new_vat_info)
    new_content = content.merge("billing_info" => billing_info)

    if old_treatment == "VAT" && new_treatment != "VAT" && status == "paid" && !content["payment_intent"]
      fail ReissueError, "Invoice was paid without a Stripe payment intent, so its VAT can't be refunded"
    end

    if old_treatment == "VAT" && new_treatment == "reverse charge"
      new_content["vat_info"] = new_vat_info
      new_content["cost"] = cost_before_vat
    elsif old_treatment != "no VAT" && new_treatment == "no VAT"
      new_content["vat_info"] = nil
      new_content["cost"] = cost_before_vat
      new_content["issuer_info"] = issuer_info(invoice_from).transform_keys!(&:to_s)
      new_content["bank_transfer_info"] = bank_transfer_info(invoice_from, usd_to_eur_rate) if content["bank_transfer_info"]
    elsif old_treatment != new_treatment
      fail ReissueError, "Reissue can't move the invoice from #{old_treatment} to #{new_treatment}"
    elsif new_treatment == "VAT" && reverse_charge_tax_id?(bi, invoice_from)
      fail ReissueError, "Tax ID #{billing_info["tax_id"]} is not validated for reverse charge (valid_vat: #{bi.valid_vat.inspect})"
    end

    new_content
  end

  def reissue_refund_cents(new_content)
    (status == "paid" && !content["refund"]) ? charge_amount_cents - charge_amount_cents(cost: new_content["cost"]) : 0
  end

  def reissue
    refund = nil
    DB.transaction do
      lock!(:no_key_update)
      new_content = reissue_content
      refund_cents = reissue_refund_cents(new_content)
      if refund_cents > 0
        stripe_refund = StripeClient.refunds.create({payment_intent: content["payment_intent"], amount: refund_cents}, {idempotency_key: "invoice-#{ubid}-reissue-refund"})
        refund = {"id" => stripe_refund.id, "amount_cents" => refund_cents, "created_at" => Time.now.utc}
        new_content["refund"] = refund
      end
      delete_pdf
      update(content: new_content)
    end
    persist(generate_pdf)
    refund
  end

  def charge
    reload # Reload to get the latest status to avoid double charging
    unless Config.stripe_secret_key
      Clog.emit("Billing is not enabled. Set STRIPE_SECRET_KEY to enable billing.")
      return true
    end

    if status != "unpaid"
      Clog.emit("Invoice already charged.", {invoice_already_charged: {ubid:, status:}})
      return true
    end

    amount = content["cost"].to_f.round(2)
    if amount < Config.minimum_invoice_charge_threshold
      update(status: "below_minimum_threshold")
      Clog.emit("Invoice cost is less than minimum charge cost.", {invoice_below_threshold: {ubid:, cost: amount}})
      send_success_email
      return true
    end

    unless (billing_info = BillingInfo[content.dig("billing_info", "id")])
      Clog.emit("Invoice doesn't have billing info.", {invoice_no_billing: {ubid:}})
      return false
    end

    if content["bank_transfer_info"]
      update(status: "waiting_transfer")
      Clog.emit("Invoice is waiting for transfer.", {invoice_waiting_transfer: {ubid:, cost: amount}})
      send_success_email
      return true
    end

    errors = []
    billing_info.payment_methods.each do |pm|
      begin
        payment_intent = StripeClient.payment_intents.create({
          amount: charge_amount_cents,
          currency: charge_currency,
          confirm: true,
          off_session: true,
          customer: billing_info.stripe_id,
          payment_method: pm.stripe_id,
        })
      rescue Stripe::CardError => e
        Clog.emit("Invoice couldn't charged.", {invoice_not_charged: {ubid:, payment_method: pm.ubid, error: e.message}})
        errors << e.message
        next
      end

      unless payment_intent.status == "succeeded"
        Clog.emit("BUG: payment intent should succeed here", {invoice_not_charged: {ubid:, payment_method: pm.ubid, intent_id: payment_intent.id, error: payment_intent.status}})
        next
      end

      Clog.emit("Invoice charged.", {invoice_charged: {ubid:, payment_method: pm.ubid, cost: amount}})
      self.status = "paid"
      content.merge!({
        "payment_method" => {
          "id" => pm.id,
          "stripe_id" => pm.stripe_id,
        },
        "payment_intent" => payment_intent.id,
        "paid_at" => Time.at(payment_intent.created).utc,
      })
      save(columns: [:status, :content])
      project.verify_by_payment(amount)

      send_success_email
      return true
    end

    Clog.emit("Invoice couldn't charged with any payment method.", {invoice_not_charged: {ubid:}})
    (content["failed_charge_attempts"] ||= []) << Time.now.utc
    save(columns: [:content])
    send_failure_email(errors)
    false
  end

  def send_success_email
    data = serialized
    pdf = generate_pdf(data)
    unless data.billing_email
      Clog.emit("Couldn't send the invoice because it has no billing information", {invoice_no_billing_info: {ubid:}})
      return
    end
    persist(pdf)
    messages = case status
    when "below_minimum_threshold"
      ["Since the invoice total of #{data.total} is below our minimum charge threshold, there will be no charges for this month."]
    when "waiting_transfer"
      ["The invoice amount of #{data.total} is pending payment via bank transfer. Please follow the bank transfer instructions at the bottom of the invoice to complete the payment."]
    when "paid"
      ["The invoice amount of #{data.total} will be debited from your credit card on file."]
    else
      fail "BUG: unexpected invoice status #{status}"
    end
    github_usage = data.items.select { it.description.include?("GitHub Runner") }.sum(&:cost)
    saved_amount = 9 * github_usage
    if saved_amount > 1
      messages << "You saved $#{saved_amount.to_i} this month using managed Ubicloud runners instead of GitHub hosted runners!"
    end

    Util.send_email(data.billing_email, "Ubicloud #{data.name} Invoice ##{data.invoice_number}",
      greeting: "Dear #{data.billing_name},",
      body: ["Please find your current invoice ##{data.invoice_number} below.",
        *messages,
        "If you have any questions, please send us a support request via support@ubicloud.com, and include your invoice number."],
      button_title: "View Invoice",
      button_link: "#{Config.base_url}#{project.path}/billing#{data.path}",
      attachments: [[filename, pdf]])
  end

  def send_failure_email(errors)
    data = serialized
    Util.send_email(billing_recipients(data.billing_email), "Urgent: Action Required to Prevent Ubicloud Service Disruption",
      greeting: "Dear #{data.billing_name},",
      body: ["We hope this message finds you well.",
        "We've noticed that your credit card on file has been declined with the following errors:",
        *errors.map { "- #{it}" },
        "The invoice amount of #{data.total} tried be debited from your credit card on file.",
        "To prevent service disruption, please update your payment information within the next two days.",
        "If you have any questions, please send us a support request via support@ubicloud.com."],
      button_title: "Update Payment Method",
      button_link: "#{Config.base_url}#{project.path}/billing")
  end

  def send_final_reminder(hours)
    now = Time.now.utc
    deadline = Time.utc(now.year, now.month, now.day, now.hour) + hours * 60 * 60
    data = serialized
    Util.send_email(billing_recipients(data.billing_email), "Final Notice: Pay Within #{hours} Hours to Prevent Ubicloud Account Suspension",
      greeting: "Dear #{data.billing_name},",
      body: ["Your Ubicloud invoice ##{data.invoice_number} for #{data.name}, totaling #{data.total}, is still unpaid.",
        "If we don't receive the payment within #{hours} hours, by #{deadline.strftime("%B %-d, %Y at %H:%M UTC")}, we will suspend your account and delete your resources.",
        "You can pay the invoice or update your payment method on the billing page of your project.",
        "If you have any questions, please send us a support request via support@ubicloud.com, and include your invoice number."],
      button_title: "Pay Invoice",
      button_link: "#{Config.base_url}#{project.path}/billing")
    deadline
  end

  def record_final_reminder_deadline(deadline)
    this.update(content: Sequel.pg_jsonb_op(:content).set(["final_reminder_deadline"], Sequel.pg_jsonb_wrap(deadline.to_s)))
  end

  def generate_pdf(data = serialized)
    pdf = Prawn::Document.new(
      page_size: "A4",
      page_layout: :portrait,
      info: {Title: filename, Creator: "Ubicloud", CreationDate: created_at},
    )
    # We use external fonts to support all UTF-8 characters
    pdf.font_families.update(
      "BeVietnamPro" => {
        normal: "assets/font/BeVietnamPro/Regular.ttf",
        semibold: "assets/font/BeVietnamPro/SemiBold.ttf",
      },
    )
    pdf.font "BeVietnamPro"

    column_width = (pdf.bounds.width / 2) - 10
    right_column_x = column_width + 20
    dark_gray = "1F2937" # --gray-800 in assets/css/app.css
    light_gray = "6B7280" # --gray-500 in assets/css/app.css
    green = "059669" # --emerald-600 in assets/css/app.css

    pdf.fill_color light_gray

    # Row 1, Left Column: Logo and issuer information
    row_y = pdf.bounds.top
    row = pdf.bounding_box([0, row_y], width: column_width) do
      path = "public/logo-primary.png"
      pdf.image path, height: 25, position: :left
      pdf.move_down 10
      pdf.text data.issuer_name, style: :semibold, color: dark_gray if data.issuer_name
      pdf.text "#{data.issuer_address},"
      pdf.text "#{data.issuer_city}, #{data.issuer_state} #{data.issuer_postal_code},"
      pdf.text data.issuer_country
      pdf.text "#{data.issuer_in_eu_vat ? "VAT" : "Tax"} ID: #{data.issuer_tax_id}" if data.issuer_tax_id
      pdf.text "CCI/KVK ID: #{data.issuer_trade_id}" if data.issuer_trade_id
    end

    # Row 1, Right Column: Invoice name and number
    pdf.bounding_box([right_column_x, row_y], width: column_width) do
      pdf.text "Invoice for #{data.name}", align: :right, style: :semibold, color: dark_gray, size: 18
      pdf.text "##{data.invoice_number}", align: :right
    end
    pdf.move_down row.height.to_i - 20

    # Row 2, Left Column: Billing information
    row_y = pdf.cursor
    row = pdf.bounding_box([0, row_y], width: column_width) do
      if data.billing_name
        pdf.text "Bill to:", style: :semibold, color: dark_gray, size: 14
        pdf.text data.company_name.to_s.strip.empty? ? data.billing_name : data.company_name, style: :semibold, color: dark_gray, size: 14
        pdf.move_down 5
        pdf.text "#{data.billing_address},"
        pdf.text "#{data.billing_city}, #{data.billing_state} #{data.billing_postal_code},"
        pdf.text data.billing_country
        pdf.text "#{data.billing_in_eu_vat ? "VAT" : "Tax"} ID: #{data.tax_id}" if data.tax_id
      end
    end

    # Row 2, Right Column: Invoice dates and note
    pdf.bounding_box([right_column_x, row_y], width: column_width) do
      right_data = [["Invoice date:", data.date], ["Due date:", data.due_date]]
      right_data << ["Note:", data.note] if data.note
      pdf.table(right_data, position: :right) do
        style(row(0..2).columns(0..2), padding: [2, 5, 2, 5], borders: [])
        style(column(0), align: :right, width: 90, text_wrap: :right, font_style: :semibold, text_color: dark_gray)
        style(column(1), align: :right)
      end
    end
    pdf.move_down row.height.to_i - 20

    # Row 3: Invoice items
    is_v2 = data.is_a?(Serializers::InvoiceV2::InvoiceData)
    items = [["RESOURCE", "DESCRIPTION", "USAGE", "AMOUNT"]]
    items += if data.items.empty?
      [[{content: "No resources", colspan: 4, align: :center, font_style: :semibold}]]
    elsif is_v2
      data.items.map do |item|
        usage_lines = [item.usage]
        amount_lines = [item.cost_humanized]
        if item.discount_amount > 0
          discount_humanized = Serializers::InvoiceV2.humanized_cost(item.discount_amount)
          usage_lines << "<color rgb='#{green}'>#{item.discount_name} (-#{item.discount_percent}%)</color>"
          amount_lines << "<color rgb='#{green}'>-#{discount_humanized}</color>"
        end
        item.credits.each do |credit|
          credit_humanized = Serializers::InvoiceV2.humanized_cost(credit.amount)
          usage_lines << "<color rgb='#{green}'>#{credit.name}</color>"
          amount_lines << "<color rgb='#{green}'>-#{credit_humanized}</color>"
        end
        [item.name, item.description, {content: usage_lines.join("\n"), inline_format: true}, {content: amount_lines.join("\n"), inline_format: true}]
      end
    else
      # No modifications to this code, to keep the generation of old invoices the same.
      data.items.map do |item|
        amount = if item.discount_amount > 0
          discount_humanized = Serializers::InvoiceV1.humanized_cost(item.discount_amount)
          discount_label = item.discount_percent ? "-#{item.discount_percent}% (-#{discount_humanized})" : "-#{discount_humanized}"
          "#{item.cost_humanized}\n<color rgb='#{green}'>#{discount_label}</color>"
        else
          item.cost_humanized
        end
        [item.name, item.description, item.usage, {content: amount, inline_format: true}]
      end
    end
    pdf.table items, header: true, width: pdf.bounds.width, cell_style: {size: 9, border_color: "E5E7EB", borders: [], padding: [5, 6, 12, 6], valign: :center} do
      style(row(0), size: 12, font_style: :semibold, text_color: dark_gray, background_color: "F9FAFB")
      style(column(0), text_color: dark_gray, borders: [:left, :top, :bottom])
      style(column(0), width: 100) if is_v2
      style(columns(-2..-1), align: :right)
      style(column(-1), borders: [:right, :top, :bottom], width: 70)
      style(columns(1..-2), borders: [:top, :bottom])
    end
    pdf.move_down 10

    # Row 4: Totals
    totals = [["Subtotal:", data.subtotal]]
    if is_v2
      totals.concat((data.discounts + data.credits).map! do
        ["#{it.name}:", "-#{it.amount}"]
      end)
    else
      totals << ((data.discount != "$0.00") ? ["Discount:", "-#{data.discount}"] : nil)
      totals << ((data.credit != "$0.00") ? ["Credit:", "-#{data.credit}"] : nil)
      totals << ((data.free_inference_tokens_credit != "$0.00") ? ["Free Inference Tokens:", "-#{data.free_inference_tokens_credit}"] : nil)
    end
    total_usd = is_v2 ? data.total_usd : data.total
    totals.concat [
      if data.vat_amount != "$0.00"
        ["VAT (#{data.vat_rate}%):", "(#{data.vat_amount_eur}) #{data.vat_amount}"]
      end,
      (total_usd != "$0.00" && data.vat_reversed) ? [{content: "VAT subject to reverse charge", colspan: 2}] : nil,
      *((is_v2 && data.usd_to_eur_rate) ? [["Total in USD:", data.total_usd], ["Exchange rate:", data.usd_to_eur_rate_string]] : nil),
      ["Total:", data.total],
    ]
    totals.compact!
    pdf.table(totals, position: :right, cell_style: {padding: [2, 5, 2, 5], borders: []}) do
      style(column(0), align: :right, font_style: :semibold, text_color: dark_gray)
      style(column(1), align: :right)
    end

    if data.bank_transfer_info
      pdf.move_down 60
      bank_transfer_info = [
        [{content: "We kindly request you to remit the amount to:", colspan: 2, font_style: :semibold}],
        *data.bank_transfer_info.to_a,
      ]
      pdf.table(bank_transfer_info, position: :left) do
        style(row(0..-1).columns(0..1), padding: [2, 5, 2, 5], borders: [])
        style(column(0), align: :right, font_style: :semibold, text_color: dark_gray)
        style(column(1), align: :left)
        style(row(0), align: :left)
      end
    end

    pdf.render
  end

  def persist(pdf)
    Invoice.blob_storage_client.put_object(
      bucket: Config.invoices_bucket_name,
      key: blob_key,
      body: pdf,
      content_type: "application/pdf",
      if_none_match: "*",
    )
  end

  def generate_download_link
    Aws::S3::Presigner.new(client: Invoice.blob_storage_client).presigned_url(:get_object,
      bucket: Config.invoices_bucket_name,
      key: blob_key,
      expires_in: 60 * 60)
  rescue
    nil
  end

  def self.blob_storage_client
    Aws::S3::Client.new(
      endpoint: Config.invoices_blob_storage_endpoint,
      access_key_id: Config.invoices_blob_storage_access_key,
      secret_access_key: Config.invoices_blob_storage_secret_key,
      region: "auto",
      request_checksum_calculation: "when_required",
      response_checksum_validation: "when_required",
    )
  end

  private

  def billing_recipients(billing_email)
    receivers = [billing_email]
    receivers.concat(Authorization.allowed_accounts_dataset(project.id, "Project:billing", project).select_map(:email))
    receivers.uniq
  end

  def vat_treatment(vat_info)
    if vat_info
      vat_info["reversed"] ? "reverse charge" : "VAT"
    else
      "no VAT"
    end
  end
end

# Table: invoice
# Columns:
#  id             | uuid                     | PRIMARY KEY
#  project_id     | uuid                     | NOT NULL
#  content        | jsonb                    | NOT NULL
#  created_at     | timestamp with time zone | NOT NULL DEFAULT now()
#  invoice_number | text                     | NOT NULL
#  begin_time     | timestamp with time zone | NOT NULL
#  end_time       | timestamp with time zone | NOT NULL
#  status         | text                     | NOT NULL DEFAULT 'unpaid'::text
# Indexes:
#  invoice_pkey             | PRIMARY KEY btree (id)
#  invoice_project_id_index | btree (project_id)
#  invoice_status_index     | btree (status)

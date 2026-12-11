# frozen_string_literal: true

require "pdf-reader"
require "stripe"
require_relative "spec_helper"

RSpec.describe Invoice do
  subject(:invoice) { described_class.create(project_id: project.id, begin_time: Time.utc(2025, 3), end_time: Time.utc(2025, 4), invoice_number: "2503-4ddfa430e8-0006", created_at: Time.now, content: {"cost" => 10, "subtotal" => 11, "credit" => 1, "discount" => 0, "resources" => [], "billing_info" => {"email" => "billing@example.com", "country" => "NL"}}, status: "unpaid") }

  let(:billing_info) { BillingInfo.create(stripe_id: "cs_1234567890") }
  let(:client) { instance_double(Aws::S3::Client) }
  let(:project) { Project.create(name: "test") }
  let(:payment_intents_service) { instance_double(Stripe::PaymentIntentService) }

  before do
    allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
    allow(StripeClient).to receive(:payment_intents).and_return(payment_intents_service)
    allow(Aws::S3::Client).to receive(:new).and_return(client)
  end

  def update_content(new_content)
    invoice.content.merge!(new_content.transform_keys(&:to_s))
    invoice.modified!(:content)
    invoice.save_changes
  end

  describe ".blob_key" do
    it "returns path with below_minimum_threshold group when status is below_minimum_threshold" do
      invoice.status = "below_minimum_threshold"
      expect(invoice.blob_key).to eq("2025/03/below_minimum_threshold/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf")
    end

    it "returns path with eu_vat_reversed group when VAT info is present and has reversed set to true" do
      update_content(vat_info: {"reversed" => true})
      expect(invoice.blob_key).to eq("2025/03/eu_vat_reversed/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf")
    end

    it "returns path with nl billing country is Netherlands" do
      update_content(billing_info: {"country" => "NL"})
      expect(invoice.blob_key).to eq("2025/03/nl/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf")
    end

    it "returns path with eu group when country is in EU VAT area but not NL" do
      update_content(billing_info: {"country" => "DE"})
      expect(invoice.blob_key).to eq("2025/03/eu/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf")
    end

    it "returns path with non_eu group when country is not in EU VAT area" do
      update_content(billing_info: {"country" => "US"})
      expect(invoice.blob_key).to eq("2025/03/non_eu/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf")
    end
  end

  describe ".send_failure_email" do
    it "sends failure email to accounts with billing permissions in addition to the provided billing email" do
      accounts = [nil, ActionType::NAME_MAP["Vm:view"], ActionType::NAME_MAP["Project:billing"]].each_with_index.map do |action_id, index|
        Account.create(email: "account#{index}@example.com").tap do |account|
          account.add_project(project)
          AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id:)
        end
      end
      update_content(billing_info: {"email" => "billing@example.com"}, resources: [], subtotal: 0.0, credit: 0.0, discount: 0.0, cost: 0.0)
      invoice.send_failure_email([])
      expect(Mail::TestMailer.deliveries.first.to).to contain_exactly("billing@example.com", accounts[0].email, accounts[2].email)
    end
  end

  describe ".send_success_email" do
    it "sends email for waiting transfers" do
      invoice.update(status: "waiting_transfer")
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      invoice.send_success_email
      expect(Mail::TestMailer.deliveries.length).to eq 1
      expect(Mail::TestMailer.deliveries.first.html_part.body).to include("Please follow the bank transfer instructions at the bottom of the invoice to complete the payment.")
    end

    it "does not send the invoice if it has no billing information" do
      update_content(billing_info: nil, resources: [], subtotal: 0.0, credit: 0.0, discount: 0.0, cost: 0.0)
      expect(Clog).to receive(:emit).with("Couldn't send the invoice because it has no billing information", instance_of(Hash)).and_call_original
      invoice.send_success_email
      expect(Mail::TestMailer.deliveries.length).to eq 0
    end

    it "fails if the status is unexpected" do
      invoice.update(status: "fraud")
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect { invoice.send_success_email }.to raise_error(RuntimeError, "BUG: unexpected invoice status fraud")
      expect(Mail::TestMailer.deliveries.length).to eq 0
    end
  end

  describe ".charge" do
    it "not charge if Stripe not enabled" do
      expect(Config).to receive(:stripe_secret_key).and_return(nil)
      expect(Clog).to receive(:emit).with("Billing is not enabled. Set STRIPE_SECRET_KEY to enable billing.").and_call_original
      expect(invoice.charge).to be true
    end

    it "not charge if already charged" do
      expect(Clog).to receive(:emit).with("Invoice already charged.", instance_of(Hash)).and_call_original
      invoice.update(status: "paid")
      expect(invoice.charge).to be true
    end

    it "not charge if less than minimum charge threshold" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, cost: 0.4)
      expect(Clog).to receive(:emit).with("Invoice cost is less than minimum charge cost.", instance_of(Hash)).and_call_original
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: "2025/03/below_minimum_threshold/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf"))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("below_minimum_threshold")
      expect(Mail::TestMailer.deliveries.length).to eq 1
    end

    it "not charge if doesn't have billing info" do
      expect(Clog).to receive(:emit).with("Invoice doesn't have billing info.", instance_of(Hash)).and_call_original
      expect(invoice.charge).to be false
    end

    it "not charge and wait for transfer if no payment methods" do
      update_content(bank_transfer_info: {"Beneficiary" => "Ubicloud B.V."}, billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"})
      expect(Clog).to receive(:emit).with("Invoice is waiting for transfer.", instance_of(Hash)).and_call_original
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("waiting_transfer")
    end

    it "not charge if all payment methods fails" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "foo@example.com"})
      payment_method1 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)
      payment_method2 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2", order: 2)

      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 1000, customer: billing_info.stripe_id, payment_method: payment_method1.stripe_id))
        .and_raise(Stripe::CardError.new("Unsufficient funds", {}))
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 1000, customer: billing_info.stripe_id, payment_method: payment_method2.stripe_id))
        .and_raise(Stripe::CardError.new("Card declined", {}))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(Clog).to receive(:emit).with("Invoice couldn't charged.", instance_of(Hash)).and_call_original.twice
      expect(Clog).to receive(:emit).with("Invoice couldn't charged with any payment method.", instance_of(Hash)).and_call_original
      expect(invoice.charge).to be false
      expect(Mail::TestMailer.deliveries.length).to eq 1
      expect(invoice.reload.content["failed_charge_attempts"].length).to eq 1
    end

    it "fails if PaymentIntent does not raise an exception in case of failure" do
      update_content(billing_info: {"id" => billing_info.id})
      payment_method = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)

      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 1000, customer: billing_info.stripe_id, payment_method: payment_method.stripe_id))
        .and_return(double(Stripe::PaymentIntent, id: "payment-intent-id", status: "failed")).twice
      # rubocop:enable RSpec/VerifiedDoubles
      expect(Clog).to receive(:emit).with("BUG: payment intent should succeed here", instance_of(Hash)).and_call_original.twice
      expect(Clog).to receive(:emit).with("Invoice couldn't charged with any payment method.", instance_of(Hash)).and_call_original.twice
      expect(invoice.charge).to be false
      expect(invoice.charge).to be false
      attempts = invoice.reload.content["failed_charge_attempts"]
      expect(attempts.length).to eq 2
      expect(attempts.map { Time.parse(it) }).to all(be_within(60).of(Time.now))
    end

    it "can charge from a correct payment method even some of them are not working" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, resources: [{"cost" => 4.3384, "line_items" => [{"cost" => 4.3384, "amount" => 5423.0, "duration" => 1, "location" => "global", "description" => "standard-2 GitHub Runner", "resource_type" => "GitHubRunnerMinutes", "resource_family" => "standard-2"}], "resource_id" => "ed0b26bf-53c4-82d2-9a00-21e5f05dc364", "resource_name" => "Daily Usage 2024-02-26"}])
      payment_method1 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", created_at: Time.now + 20)
      payment_method2 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2", created_at: Time.now + 10)
      payment_method3 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_3", created_at: Time.now)
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 1000, customer: billing_info.stripe_id, payment_method: payment_method1.stripe_id))
        .and_raise(Stripe::CardError.new("Declined", {}))
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 1000, customer: billing_info.stripe_id, payment_method: payment_method2.stripe_id))
        .and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890", created: 1760000000))
      expect(payment_intents_service).not_to receive(:create).with(hash_including(payment_method: payment_method3.stripe_id))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(Clog).to receive(:emit).with("Invoice couldn't charged.", instance_of(Hash)).and_call_original
      expect(Clog).to receive(:emit).with("Invoice charged.", instance_of(Hash)).and_call_original
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("paid")
      expect(project.reload.reputation).to eq("verified")
      expect(invoice.content["payment_method"]["id"]).to eq(payment_method2.id)
      expect(invoice.content["payment_intent"]).to eq("pi_1234567890")
      expect(invoice.reload.content["paid_at"]).to eq("2025-10-09 08:53:20 UTC")
      expect(Mail::TestMailer.deliveries.length).to eq 1
      expect(Mail::TestMailer.deliveries.first.attachments.length).to eq 1
    end

    it "charges in EUR if invoice has USD to EUR rate" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, invoice_version: 2, discounts: [], credits: [], cost: 10.005, usd_to_eur_rate: 0.9)
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 900, currency: "eur")).and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890", created: 1760000000))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("paid")
      text_part = Mail::TestMailer.deliveries.first.text_part
      expect(text_part.charset).to eq("UTF-8")
      expect(text_part.decoded).to include("The invoice amount of €9.00 will be debited")
    end

    it "charges only the amount due after prepayments" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, invoice_version: 2, discounts: [], credits: [], cost: 10, prepayments: [{"name" => "Prepaid cache storage for test/repo", "amount" => 3.5}])
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(amount: 650, currency: "usd")).and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890", created: 1760000000))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("paid")
      expect(project.reload.reputation).to eq("verified")
      expect(Mail::TestMailer.deliveries.first.text_part.decoded).to include("The invoice amount of $6.50 will be debited")
    end

    it "does not charge if prepayments cover the invoice" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, cost: 10, prepayments: [{"name" => "Prepaid cache storage for test/repo", "amount" => 10}])
      expect(payment_intents_service).not_to receive(:create)
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: "2025/03/below_minimum_threshold/Ubicloud-2025-03-2503-4ddfa430e8-0006.pdf"))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("below_minimum_threshold")
      expect(Mail::TestMailer.deliveries.first.text_part.decoded).to include("Since the invoice amount due of $0.00 is below our minimum charge threshold")
    end

    it "does not update project reputation if cost is less than 5" do
      update_content(billing_info: {"id" => billing_info.id, "email" => "customer@example.com", "country" => "NL"}, cost: 4)
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890", created: 1760000000))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(client).to receive(:put_object).with(hash_including(bucket: Config.invoices_bucket_name, key: invoice.blob_key))
      expect(invoice.charge).to be true
      expect(invoice.status).to eq("paid")
      expect(project.reload.reputation).to eq("new")
      expect(Mail::TestMailer.deliveries.length).to eq 1
    end
  end

  describe ".charge_amount_cents" do
    it "rounds to cents" do
      update_content(cost: 1.005)
      expect(invoice.charge_amount_cents).to eq(101)
      expect(invoice.total_humanized).to eq("$1.01")
    end

    it "does not lose a cent to floating point error" do
      update_content(cost: 0.29)
      expect(invoice.charge_amount_cents).to eq(29)
      expect(invoice.total_humanized).to eq("$0.29")
    end

    it "converts to EUR if invoice has USD to EUR rate" do
      update_content(cost: 10.0, usd_to_eur_rate: 0.9)
      expect(invoice.charge_amount_cents).to eq(900)
    end

    it "subtracts prepayments in the invoice currency" do
      update_content(cost: 10.0, usd_to_eur_rate: 0.9, prepayments: [{"name" => "Prepaid", "amount" => 2.0}])
      expect(invoice.charge_amount_cents).to eq(720)
      expect(invoice.total_humanized).to eq("€9.00")
      expect(invoice.amount_due_humanized).to eq("€7.20")
      expect(invoice.payable?).to be true
    end

    it "is not payable if prepayments cover the cost" do
      update_content(prepayments: [{"name" => "Prepaid", "amount" => 10.0}])
      expect(invoice.charge_amount_cents).to eq(0)
      expect(invoice.payable?).to be false
    end
  end

  describe ".after_destroy" do
    it "deletes the invoice PDF" do
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: invoice.blob_key)
      invoice.destroy
      expect(invoice).not_to exist
    end
  end

  describe ".delete_pdf" do
    it "deletes only the invoice PDF" do
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: invoice.blob_key)
      invoice.delete_pdf
      expect(invoice).to exist
    end

    it "ignores if the invoice PDF already deleted" do
      expect(client).to receive(:delete_object).and_raise(Aws::S3::Errors::NoSuchKey.new(nil, nil))
      invoice.delete_pdf
    end
  end

  describe ".persist" do
    it "uploads the invoice" do
      pdf = invoice.generate_pdf
      expect(client).to receive(:put_object).with(bucket: Config.invoices_bucket_name, key: invoice.blob_key, content_type: "application/pdf", if_none_match: "*", body: pdf)
      invoice.persist(pdf)
    end
  end

  describe ".generate_pdf" do
    def line_item(cost:, discount: nil)
      item = {
        "description" => "standard-2 Virtual Machine",
        "duration" => 60, "amount" => 1.0, "cost" => cost,
        "resource_type" => "VmVCpu", "resource_family" => "standard",
      }
      item["discount"] = discount if discount
      item
    end

    def pdf_text
      PDF::Reader.new(StringIO.new(invoice.generate_pdf)).pages.map(&:text).join(" ")
    end

    it "renders the discount label for line items with a discount" do
      update_content(
        subtotal: 10.0, cost: 8.0, credit: 0.0, discount: 0.0,
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0, discount: {"percent" => 20, "amount" => 2.0})]}],
      )
      text = pdf_text
      expect(text).to match(/-20%[^$]*\$2\.000/m)
    end

    it "renders only the dollar amount when the percent is unknown (mixed-discount aggregation)" do
      discounted = Array.new(60) { line_item(cost: 0.5, discount: {"percent" => 20, "amount" => 0.1}) }
      undiscounted = Array.new(50) { line_item(cost: 0.5) }
      update_content(
        subtotal: 49.0, cost: 49.0, credit: 0.0, discount: 0.0,
        resources: [{"resource_name" => "vm-aggregated", "line_items" => discounted + undiscounted}],
      )
      text = pdf_text
      expect(text).to include("-$6.000")
      expect(text).not_to match(/-\d+%/)
    end

    it "does not render any discount label when no items are discounted" do
      update_content(
        subtotal: 10.0, cost: 10.0, credit: 0.0, discount: 0.0,
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      expect(pdf_text).not_to match(/-\d+%/)
    end

    it "renders the discount total when the invoice has a nonzero discount" do
      update_content(
        subtotal: 10.0, cost: 8.0, credit: 0.0, discount: 2.0,
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      text = pdf_text
      expect(text).to include("Discount:")
      expect(text).to include("-$2.00")
    end

    it "renders the free inference tokens credit total when nonzero" do
      update_content(
        subtotal: 10.0, cost: 8.0, credit: 0.0, discount: 0.0, free_inference_tokens_credit: 2.0,
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      text = pdf_text
      expect(text).to include("Free Inference Tokens:")
      expect(text).to include("-$2.00")
    end

    it "renders the discounts and credits breakdown for invoice_version 2" do
      update_content(
        invoice_version: 2, subtotal: 10.0, cost: 7.0, credit: 0.0, discount: 0.0,
        discounts: [{"name" => "Test Discount", "amount" => 1.0}],
        credits: [{"name" => "Test Credit", "amount" => 2.0}],
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      text = pdf_text
      expect(text).to include("Test Discount:")
      expect(text).to include("Test Credit:")
      expect(text).to include("-$1.00")
      expect(text).to include("-$2.00")
    end

    it "renders the prepayments and the amount due for invoice_version 2" do
      update_content(
        invoice_version: 2, subtotal: 10.0, cost: 10.0, credit: 0.0, discount: 0.0,
        discounts: [], credits: [],
        prepayments: [{"name" => "Prepaid cache storage for test/repo", "amount" => 3.5}],
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      text = pdf_text
      expect(text).to include("Prepaid cache storage for test/repo:")
      expect(text).to include("-$3.50")
      expect(text).to match(/Amount due:\s+\$6\.50/)
    end

    it "renders the discount name alongside the percent for a named per-item discount" do
      update_content(
        invoice_version: 2, subtotal: 10.0, cost: 8.0, credit: 0.0, discount: 0.0,
        discounts: [], credits: [],
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0, discount: {"percent" => 20, "amount" => 2.0, "name" => "YC Discount"})]}],
      )
      text = pdf_text
      expect(text).to match(/YC Discount\s*\(-20%\)[^$]*\$2\.000/m)
    end

    it "renders a per-item credit's name and amount" do
      item = line_item(cost: 10.0)
      item["credits"] = [{"name" => "YC Credit", "amount" => 1.5}]
      update_content(
        invoice_version: 2, subtotal: 10.0, cost: 8.5, credit: 1.5, discount: 0.0,
        discounts: [], credits: [],
        resources: [{"resource_name" => "vm-test", "line_items" => [item]}],
      )
      text = pdf_text
      expect(text).to match(/YC Credit[^$]*-\$1\.500/m)
    end

    it "renders the total in EUR if invoice has USD to EUR rate" do
      update_content(
        invoice_version: 2, subtotal: 10.0, cost: 10.0, credit: 0.0, discount: 0.0,
        discounts: [], credits: [], usd_to_eur_rate: 0.9,
        resources: [{"resource_name" => "vm-test", "line_items" => [line_item(cost: 10.0)]}],
      )
      text = pdf_text
      expect(text).to match(/Total in USD:\s+\$10\.00/)
      expect(text).to match(/Exchange rate:\s+1 USD = 0\.9000 EUR/)
      expect(text).to match(/Total:\s+€9\.00/)
    end

    it "renders the total in USD if invoice does not have USD to EUR rate" do
      text = pdf_text
      expect(text).not_to include("Exchange rate:")
      expect(text).to match(/Total:\s+\$10\.00/)
    end
  end

  describe ".reissuable?" do
    before { invoice.update(created_at: Time.utc(2026, 12, 1), status: "paid") }

    it "is true for paid and unpaid invoices through the 10th of the month they were issued in" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 10, 23, 59, 59)).twice
      expect(invoice.reissuable?).to be true
      invoice.status = "unpaid"
      expect(invoice.reissuable?).to be true
    end

    it "is false after the 10th of the month the invoice was issued in, and for other statuses" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 11))
      expect(invoice.reissuable?).to be false
      invoice.status = "waiting_transfer"
      expect(invoice.reissuable?).to be false
    end
  end

  describe ".reissue" do
    let(:customers_service) { instance_double(Stripe::CustomerService) }
    let(:refunds_service) { instance_double(Stripe::RefundService) }
    let(:eu_key) { "2026/11/eu/Ubicloud-2026-11-2611-4ddfa430e8-0001.pdf" }
    let(:reversed_key) { "2026/11/eu_vat_reversed/Ubicloud-2026-11-2611-4ddfa430e8-0001.pdf" }
    let(:non_eu_key) { "2026/11/non_eu/Ubicloud-2026-11-2611-4ddfa430e8-0001.pdf" }
    let(:inc_issuer_info) { {"name" => "Ubicloud Inc.", "address" => "310 Santa Ana Avenue", "country" => "US", "city" => "San Francisco", "state" => "CA", "postal_code" => "94127"} }
    let(:vat_invoice) do
      described_class.create(project_id: project.id, begin_time: Time.utc(2026, 11), end_time: Time.utc(2026, 12), invoice_number: "2611-4ddfa430e8-0001", created_at: Time.utc(2026, 12, 1), status: "paid", content: {
        "cost" => 33.118, "subtotal" => 27.37, "credit" => 0, "discount" => 0, "resources" => [],
        "billing_info" => {"id" => billing_info.id, "name" => "ACME", "email" => "billing@example.com", "country" => "ES", "in_eu_vat" => true},
        "issuer_info" => {"name" => "Ubicloud B.V."},
        "vat_info" => {"rate" => 21, "reversed" => false, "amount" => 5.748, "eur_rate" => 0.92},
        "payment_intent" => "pi_123",
      })
    end

    def stripe_customer(tax_id: "ES44914581C", country: "ES")
      {"name" => "ACME", "email" => "billing@example.com", "metadata" => {"tax_id" => tax_id, "company_name" => "ACME S.L."}, "address" => {"line1" => "Calle Mayor 1", "city" => "Madrid", "postal_code" => "28013", "country" => country}}
    end

    def reissued_billing_info(tax_id: "ES44914581C", country: "ES", in_eu_vat: true)
      {"name" => "ACME", "email" => "billing@example.com", "address" => "Calle Mayor 1", "country" => country, "city" => "Madrid", "state" => nil, "postal_code" => "28013", "tax_id" => tax_id, "company_name" => "ACME S.L.", "note" => nil, "id" => billing_info.id, "ubid" => billing_info.ubid, "in_eu_vat" => in_eu_vat}
    end

    def expect_gb_customer
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return(stripe_customer(tax_id: nil, country: "GB")).at_least(:once)
    end

    def expect_refund(amount)
      expect(StripeClient).to receive(:refunds).and_return(refunds_service)
      expect(refunds_service).to receive(:create).with({payment_intent: "pi_123", amount:}, {idempotency_key: "invoice-#{vat_invoice.ubid}-reissue-refund"})
    end

    def expect_pdf_replaced(old_key, new_key)
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: old_key)
      expect(client).to receive(:put_object).with(bucket: Config.invoices_bucket_name, key: new_key, body: instance_of(String), content_type: "application/pdf", if_none_match: "*")
    end

    before do
      allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 3))
      allow(StripeClient).to receive(:customers).and_return(customers_service)
      # Each reload of the project's billing info fetches the Stripe customer again.
      allow(customers_service).to receive(:retrieve).with("cs_1234567890").and_return(stripe_customer)
      project.update(billing_info_id: billing_info.id)
    end

    it "removes the VAT and refunds it once the project qualifies for reverse charge" do
      billing_info.update(valid_vat: true)
      content = vat_invoice.content.to_h
      expect_refund(575).ordered.and_return(Stripe::Refund.construct_from(id: "re_123"))
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: eu_key).ordered
      pdf = nil
      expect(client).to receive(:put_object).with(bucket: Config.invoices_bucket_name, key: reversed_key, body: instance_of(String), content_type: "application/pdf", if_none_match: "*").ordered do |**args|
        pdf = args[:body]
      end

      expect(vat_invoice.reissue).to eq({"id" => "re_123", "amount_cents" => 575, "created_at" => Time.utc(2026, 12, 3)})
      expect(vat_invoice.reload.content).to eq(content.merge(
        "billing_info" => reissued_billing_info,
        "vat_info" => {"rate" => 0, "reversed" => true},
        "cost" => 27.37,
        "refund" => {"id" => "re_123", "amount_cents" => 575, "created_at" => "2026-12-03 00:00:00 UTC"},
      ))
      text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join(" ")
      expect(text).to include("VAT ID: ES44914581C")
      expect(text).to include("VAT subject to reverse charge")
    end

    it "refunds the VAT in EUR for an invoice charged in EUR" do
      billing_info.update(valid_vat: true)
      vat_invoice.update(content: vat_invoice.content.merge("usd_to_eur_rate" => 0.9183))
      expect_refund(528).and_return(Stripe::Refund.construct_from(id: "re_123"))
      expect_pdf_replaced(eu_key, reversed_key)
      expect(vat_invoice.reissue).to eq({"id" => "re_123", "amount_cents" => 528, "created_at" => Time.utc(2026, 12, 3)})
    end

    it "removes the VAT from an unpaid invoice without a refund" do
      billing_info.update(valid_vat: true)
      vat_invoice.update(status: "unpaid")
      content = vat_invoice.content.to_h
      expect(StripeClient).not_to receive(:refunds)
      expect_pdf_replaced(eu_key, reversed_key)
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content).to eq(content.merge("billing_info" => reissued_billing_info, "vat_info" => {"rate" => 0, "reversed" => true}, "cost" => 27.37))
    end

    it "refreshes the billing info and keeps the VAT for a customer without a tax ID" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return(stripe_customer(tax_id: nil)).at_least(:once)
      content = vat_invoice.content.to_h
      expect(StripeClient).not_to receive(:refunds)
      expect_pdf_replaced(eu_key, eu_key)
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content).to eq(content.merge("billing_info" => reissued_billing_info(tax_id: nil)))
    end

    it "does not refund the VAT again when reissued a second time" do
      billing_info.update(valid_vat: true)
      expect_refund(575).and_return(Stripe::Refund.construct_from(id: "re_123"))
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: eu_key)
      expect(client).to receive(:delete_object).with(bucket: Config.invoices_bucket_name, key: reversed_key)
      expect(client).to receive(:put_object).with(bucket: Config.invoices_bucket_name, key: reversed_key, body: instance_of(String), content_type: "application/pdf", if_none_match: "*").twice
      vat_invoice.reissue
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content["refund"]).to eq({"id" => "re_123", "amount_cents" => 575, "created_at" => "2026-12-03 00:00:00 UTC"})
    end

    it "removes the VAT without a refund when the invoice already records a refund" do
      billing_info.update(valid_vat: true)
      refund = {"id" => "re_123", "amount_cents" => 575, "created_at" => "2026-12-02 00:00:00 UTC"}
      vat_invoice.update(content: vat_invoice.content.merge("refund" => refund))
      content = vat_invoice.content.to_h
      expect(StripeClient).not_to receive(:refunds)
      expect_pdf_replaced(eu_key, reversed_key)
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content).to eq(content.merge("billing_info" => reissued_billing_info, "vat_info" => {"rate" => 0, "reversed" => true}, "cost" => 27.37))
    end

    it "leaves the invoice and its PDF unchanged when the refund fails" do
      billing_info.update(valid_vat: true)
      content = vat_invoice.content.to_h
      expect_refund(575).and_raise(Stripe::InvalidRequestError.new("Charge ch_123 has already been refunded.", "amount"))
      expect { vat_invoice.reissue }.to raise_error(Stripe::InvalidRequestError, "Charge ch_123 has already been refunded.")
      expect(vat_invoice.reload.content).to eq(content)
    end

    it "refuses while the tax ID is not validated for reverse charge" do
      content = vat_invoice.content.to_h
      expect { vat_invoice.reissue }.to raise_error(described_class::ReissueError, "Tax ID ES44914581C is not validated for reverse charge (valid_vat: nil)")
      expect(vat_invoice.reload.content).to eq(content)
    end

    it "removes the VAT, refunds it, and moves the invoice to Ubicloud Inc. once the billing country is outside the EU" do
      expect_gb_customer
      content = vat_invoice.content.to_h
      expect_refund(575).and_return(Stripe::Refund.construct_from(id: "re_123"))
      expect_pdf_replaced(eu_key, non_eu_key)
      expect(vat_invoice.reissue).to eq({"id" => "re_123", "amount_cents" => 575, "created_at" => Time.utc(2026, 12, 3)})
      expect(vat_invoice.reload.content).to eq(content.merge(
        "billing_info" => reissued_billing_info(tax_id: nil, country: "GB", in_eu_vat: false),
        "issuer_info" => inc_issuer_info,
        "vat_info" => nil,
        "cost" => 27.37,
        "refund" => {"id" => "re_123", "amount_cents" => 575, "created_at" => "2026-12-03 00:00:00 UTC"},
      ))
    end

    it "removes the reverse charge and moves the invoice to Ubicloud Inc. without a refund" do
      vat_invoice.update(content: vat_invoice.content.merge("vat_info" => {"rate" => 0, "reversed" => true}, "cost" => 27.37))
      expect_gb_customer
      content = vat_invoice.content.to_h
      expect(StripeClient).not_to receive(:refunds)
      expect_pdf_replaced(reversed_key, non_eu_key)
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content).to eq(content.merge("billing_info" => reissued_billing_info(tax_id: nil, country: "GB", in_eu_vat: false), "issuer_info" => inc_issuer_info, "vat_info" => nil))
    end

    it "switches the bank transfer details of an unpaid invoice to Ubicloud Inc." do
      vat_invoice.update(status: "unpaid", content: vat_invoice.content.merge("bank_transfer_info" => {"Beneficiary" => "Ubicloud B.V."}))
      expect_gb_customer
      expect(StripeClient).not_to receive(:refunds)
      expect_pdf_replaced(eu_key, non_eu_key)
      expect(vat_invoice.reissue).to be_nil
      expect(vat_invoice.reload.content["bank_transfer_info"]).to eq({
        "Beneficiary" => "Ubicloud Inc.",
        "Beneficiary address" => "310 Santa Ana Ave, San Francisco, CA 94127",
        "ABA/Routing number" => "121145349",
        "Account number" => "974842159957503",
        "Bank/Payment institution" => "Column NA - Brex",
        "Bank address" => "1 Letterman Drive Building A, Suite A4-700, San Francisco, CA 94129",
      })
    end

    it "keeps Ubicloud B.V. as the issuer of an invoice charged in EUR" do
      vat_invoice.update(content: vat_invoice.content.merge("usd_to_eur_rate" => 0.9183))
      expect_gb_customer
      expect_refund(528).and_return(Stripe::Refund.construct_from(id: "re_123"))
      expect_pdf_replaced(eu_key, non_eu_key)
      vat_invoice.reissue
      expect(vat_invoice.reload.content["issuer_info"]).to eq({"name" => "Ubicloud B.V.", "address" => "Turfschip 267", "country" => "NL", "city" => "Amstelveen", "postal_code" => "1186 XK", "tax_id" => "NL864651442B01", "trade_id" => "88492729", "in_eu_vat" => true})
    end

    it "refuses to add VAT" do
      vat_invoice.update(content: vat_invoice.content.merge("vat_info" => nil, "cost" => 27.37))
      expect { vat_invoice.reissue_content }.to raise_error(described_class::ReissueError, "Reissue can't move the invoice from no VAT to VAT")
    end

    it "refuses a paid invoice without a payment intent to refund" do
      billing_info.update(valid_vat: true)
      vat_invoice.update(content: vat_invoice.content.merge("payment_intent" => nil))
      expect { vat_invoice.reissue_content }.to raise_error(described_class::ReissueError, "Invoice was paid without a Stripe payment intent, so its VAT can't be refunded")
    end

    it "refuses when the project has no billing info" do
      project.update(billing_info_id: nil)
      expect { vat_invoice.reissue_content }.to raise_error(described_class::ReissueError, "Project has no billing info")
    end

    it "refuses an invoice that is not reissuable" do
      vat_invoice.update(status: "waiting_transfer")
      expect { vat_invoice.reissue_content }.to raise_error(described_class::ReissueError, "Only paid or unpaid invoices can be reissued, until the 10th of the month they were issued in")
    end
  end

  describe ".generate_download_link" do
    it "generates a presigned URL for PDF" do
      url_presigner = instance_double(Aws::S3::Presigner)
      allow(Aws::S3::Presigner).to receive(:new).with(client:).and_return(url_presigner)

      url = "https://ubicloud-invoices.something.eu.r2.cloudflare.com/presigned_url"
      expect(url_presigner).to receive(:presigned_url).with(:get_object, {
        bucket: Config.invoices_bucket_name,
        expires_in: 3600,
        key: invoice.blob_key,
      }).and_return(url)

      expect(invoice.generate_download_link).to eq(url)
    end
  end
end

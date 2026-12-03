# frozen_string_literal: true

require_relative "../spec_helper"
require "aws-sdk-s3"
require "pdf-reader"
require "stripe"

RSpec.describe Clover, "billing" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }
  let(:billing_info) do
    bi = BillingInfo.create(stripe_id: "cs_1234567890")
    project.update(billing_info_id: bi.id)
    bi
  end

  let(:payment_method) { PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1234567890") }

  def stripe_object(hash)
    Stripe::StripeObject.construct_from(hash.transform_values { it.is_a?(Hash) ? stripe_object(it) : it })
  end

  before do
    login(user.email)
  end

  it "disabled when Stripe secret key not provided" do
    allow(Config).to receive(:stripe_secret_key).and_return(nil)

    visit project.path
    within "#desktop-menu" do
      expect { click_link "Billing" }.to raise_error Capybara::ElementNotFound
    end
    expect(page.title).to eq("Ubicloud - #{project.name}")

    visit "#{project.path}/billing"
    expect(page.status_code).to eq(501)
    expect(page.body).to eq "Billing is not enabled. Set STRIPE_SECRET_KEY to enable billing."
  end

  context "when Stripe enabled" do
    let(:customers_service) { instance_double(Stripe::CustomerService) }
    let(:payment_methods_service) { instance_double(Stripe::PaymentMethodService) }
    let(:payment_intents_service) { instance_double(Stripe::PaymentIntentService) }
    let(:setup_intents_service) { instance_double(Stripe::SetupIntentService) }
    let(:checkout_sessions_service) { instance_double(Stripe::Checkout::SessionService) }

    before do
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
      allow(StripeClient).to receive_messages(
        customers: customers_service,
        payment_methods: payment_methods_service,
        payment_intents: payment_intents_service,
        setup_intents: setup_intents_service,
        checkout: instance_double(Stripe::CheckoutService, sessions: checkout_sessions_service),
      )
    end

    it "raises forbidden when does not have permissions" do
      project_wo_permissions
      visit "#{project_wo_permissions.path}/billing"

      expect(page.title).to eq("Ubicloud - Forbidden")
      expect(page.status_code).to eq(403)
      expect(page).to have_content "Forbidden"
    end

    it "shows spending cutoff note when there is no billing info" do
      visit "#{project.path}/billing"
      within("#spending-cutoff-note") do
        expect(page).to have_content "This project does not currently have a spending cutoff. You can add one using the form below."
        expect(page).to have_content "Without a spending cutoff, there is no limit on the resources"
        expect(page).to have_no_content "This project currently has a spending cutoff"
      end

      UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 250, cutoff: true)
      visit "#{project.path}/billing"
      within("#spending-cutoff-note") do
        expect(page).to have_content "This project currently has a spending cutoff of $250, which you can update using the form below."
        expect(page).to have_no_content "does not currently have a spending cutoff"
        click_link "form below"
      end
      expect(page.title).to eq "Ubicloud - Project Billing"
      expect(find_by_id("cutoff_limit").value).to eq "250"
    end

    it "can create billing info" do
      # rubocop:disable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:create).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
      expect(payment_intents_service).to receive(:create).and_return(double(Stripe::PaymentIntent, status: "requires_capture", id: "pi_1234567890", amount: 100))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"customer" => "cs_1234567890", "payment_method" => "pm_1234567890"})
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Test Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).exactly(4)
      expect(payment_methods_service).to receive(:retrieve).with("pm_1234567890").and_return(stripe_object("card" => {"brand" => "visa"}, "billing_details" => {})).exactly(4)

      visit project.path

      within "#desktop-menu" do
        click_link "Billing"
      end

      expect(page.title).to eq("Ubicloud - Project Billing")
      click_button "Add new billing information"

      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(page).to have_flash_notice("Payment method added successfully. $#{PaymentMethod[stripe_id: "pm_1234567890"].preauth_amount / 100} is authorized on your card for verification purposes. It's canceled already and depending on your bank, it may take up to two weeks to refund the money.")

      billing_info = project.reload.billing_info
      expect(page.status_code).to eq(200)
      expect(billing_info.stripe_id).to eq("cs_1234567890")
      expect(page).to have_field("Billing Name", with: "ACME Inc.")
      expect(billing_info.payment_methods.first.stripe_id).to eq("pm_1234567890")
      expect(page).to have_content "Visa"
      expect(page).to have_no_content "100%"

      now = Time.now.utc
      ResourceDiscount.create(project_id: project.id, discount_percent: 100, active_from: Time.utc(now.year, now.month), name: "Full discount")
      ResourceCredit.create(project_id: project.id, amount: 3.5, active_from: Time.utc(now.year, now.month), name: "LNM")
      page.refresh
      expect(page).to have_content "Discount"
      expect(page).to have_content "Full discount"
      expect(page).to have_content "100%"
      expect(page).to have_content "LNM"
      expect(page).to have_content "$3.50"

      ResourceDiscount.first(project_id: project.id).update(name: "")
      ResourceCredit.create(project_id: project.id, amount: 1, active_from: Time.utc(now.year, now.month), name: "Used Credit").update(amount: 0)
      page.refresh
      expect(page).to have_content "Discount: 100%"
      expect(page).to have_content "LNM: $3.50"
      expect(page).to have_no_content "Used Credit"
    end

    context "when card pre-authorization fails" do
      let(:preauth_params) { {amount: be_between(100, 500), currency: "usd", confirm: true, off_session: true, capture_method: "manual", customer: "cs_1234567890", payment_method: "pm_1234567890"} }

      before do
        expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
        expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"customer" => "cs_1234567890", "payment_method" => "pm_1234567890"})
        expect(payment_methods_service).to receive(:retrieve).with("pm_1234567890").and_return(stripe_object("card" => {"brand" => "visa"}))
      end

      it "can not create billing info with unauthorized payment" do
        # rubocop:disable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:create).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
        expect(payment_intents_service).to receive(:create).with(preauth_params).and_return(double(Stripe::PaymentIntent, status: "canceled", id: "pi_1234567890"))
        # rubocop:enable RSpec/VerifiedDoubles
        expect(Clog).to receive(:emit).with("Couldn't pre-authorize card", {card_authorization: {project_id: project.id, customer_stripe_id: "cs_1234567890", payment_intent_status: "canceled", payment_intent_id: "pi_1234567890"}}).and_call_original

        visit project.path

        within "#desktop-menu" do
          click_link "Billing"
        end

        expect(page.title).to eq("Ubicloud - Project Billing")
        click_button "Add new billing information"

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error("We couldn't pre-authorize your card for verification. Please make sure it can be pre-authorized up to $5 or contact our support team at support@ubicloud.com.")
      end

      it "logs the decline reason and payment intent of a card error" do
        card_error = Stripe::CardError.new("Your card has insufficient funds.", nil, code: "card_declined", json_body: {error: {code: "card_declined", decline_code: "insufficient_funds", message: "Your card has insufficient funds.", payment_intent: {id: "pi_1234567890", object: "payment_intent", status: "requires_payment_method"}}})
        expect(payment_intents_service).to receive(:create).with(preauth_params).and_raise(card_error)
        expect(Clog).to receive(:emit).with("Couldn't pre-authorize card", {card_authorization: {project_id: project.id, customer_stripe_id: "cs_1234567890", error_class: "Stripe::CardError", code: "card_declined", decline_code: "insufficient_funds", message: "Your card has insufficient funds.", payment_intent_id: "pi_1234567890"}}).and_call_original

        visit "#{project.path}/billing/success?session_id=session_123"

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error("We couldn't pre-authorize your card for verification. Please make sure it can be pre-authorized up to $5 or contact our support team at support@ubicloud.com.")
      end

      it "logs the class and message of an error without an error object" do
        expect(payment_intents_service).to receive(:create).with(preauth_params).and_raise(Stripe::APIConnectionError.new("Could not connect to Stripe."))
        expect(Clog).to receive(:emit).with("Couldn't pre-authorize card", {card_authorization: {project_id: project.id, customer_stripe_id: "cs_1234567890", error_class: "Stripe::APIConnectionError", code: nil, decline_code: nil, message: "Could not connect to Stripe.", payment_intent_id: nil}}).and_call_original

        visit "#{project.path}/billing/success?session_id=session_123"

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error("We couldn't pre-authorize your card for verification. Please make sure it can be pre-authorized up to $5 or contact our support team at support@ubicloud.com.")
      end
    end

    describe "card issued in India" do
      let(:return_path) { "#{project.path}/billing/success?session_id=session_123" }

      before do
        allow(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
        allow(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"customer" => "cs_1234567890", "payment_method" => "pm_1234567890"})
        allow(payment_methods_service).to receive(:retrieve).with("pm_1234567890").and_return(stripe_object("card" => {"brand" => "visa", "country" => "IN"}))
      end

      it "pre-authorizes the card on-session with 3D Secure" do
        allow(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "MG Road", "country" => "IN"}, "metadata" => {}})
        expect(payment_intents_service).to receive(:create).with({
          amount: kind_of(Integer),
          currency: "usd",
          confirm: true,
          capture_method: "manual",
          customer: "cs_1234567890",
          payment_method: "pm_1234567890",
          payment_method_options: {card: {request_three_d_secure: "any"}},
          return_url: "#{Config.base_url}#{return_path}",
        }).and_return(stripe_object("id" => "pi_1234567890", "status" => "requires_action", "next_action" => {"redirect_to_url" => {"url" => "#{return_path}&payment_intent=pi_1234567890"}}))
        expect(payment_intents_service).to receive(:retrieve).with("pi_1234567890").and_return(stripe_object("id" => "pi_1234567890", "status" => "requires_capture", "amount" => 300, "customer" => "cs_1234567890", "payment_method" => "pm_1234567890"))

        visit return_path

        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_flash_notice("Payment method added successfully. $3 is authorized on your card for verification purposes. It's canceled already and depending on your bank, it may take up to two weeks to refund the money.")
        expect(PaymentMethod[stripe_id: "pm_1234567890"]).to have_attributes(preauth_intent_id: "pi_1234567890", preauth_amount: 300)
      end

      it "does not add the card when 3D Secure fails" do
        expect(payment_intents_service).to receive(:retrieve).with("pi_1234567890").and_return(stripe_object("id" => "pi_1234567890", "status" => "requires_payment_method", "amount" => 300, "customer" => "cs_1234567890", "payment_method" => "pm_1234567890"))
        expect(Clog).to receive(:emit).with("Couldn't pre-authorize card", {card_authorization: {project_id: project.id, customer_stripe_id: "cs_1234567890", payment_intent_status: "requires_payment_method", payment_intent_id: "pi_1234567890"}}).and_call_original

        visit "#{return_path}&payment_intent=pi_1234567890"

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error("We couldn't pre-authorize your card for verification. Please make sure it can be pre-authorized up to $5 or contact our support team at support@ubicloud.com.")
        expect(PaymentMethod[stripe_id: "pm_1234567890"]).to be_nil
      end

      it "does not accept a payment intent of another payment method" do
        expect(payment_intents_service).to receive(:retrieve).with("pi_1234567890").and_return(stripe_object("id" => "pi_1234567890", "status" => "requires_capture", "amount" => 300, "customer" => "cs_1234567890", "payment_method" => "pm_other"))
        expect(Clog).to receive(:emit).with("Couldn't pre-authorize card", {card_authorization: {project_id: project.id, customer_stripe_id: "cs_1234567890", payment_intent_mismatch: true, payment_intent_id: "pi_1234567890"}}).and_call_original

        visit "#{return_path}&payment_intent=pi_1234567890"

        expect(page.status_code).to eq(400)
        expect(PaymentMethod[stripe_id: "pm_1234567890"]).to be_nil
      end
    end

    it "can update billing info" do
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "New Inc.", "email" => "new@example.com", "address" => {"country" => "DE", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "DE456789"}},
      ).at_least(:once)
      expect(customers_service).to receive(:update).with(billing_info.stripe_id, anything)
      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      fill_in "Billing Name", with: "New Inc."
      select "United States", from: "Country"

      click_button "Update"

      expect(page).to have_flash_notice("Billing info updated")
      expect(page.status_code).to eq(200)
      expect(page).to have_field("Billing Name", with: "New Inc.")
      expect(page).to have_field("Country", with: "DE")
    end

    it "shows error when updating billing info without an address" do
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => nil, "metadata" => {}},
      ).at_least(:once)
      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(page).to have_field("Billing Name", with: "Old Inc.")

      fill_in "Billing Name", with: "New Inc."
      select "Netherlands", from: "Country"

      click_button "Update"

      expect(page.status_code).to eq(400)
      expect(page).to have_flash_error("empty string provided for parameter address")
    end

    it "can update tax id" do
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "New Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "NL456789"}},
      ).at_least(:once)
      expect(customers_service).to receive(:update).with(billing_info.stripe_id, anything).at_least(:once)
      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      fill_in "VAT ID", with: "NL 456-789"

      click_button "Update"

      expect(page.status_code).to eq(200)
      expect(page).to have_field("Billing Name", with: "New Inc.")
      expect(page).to have_field("Country", with: "NL")
      expect(page).to have_field("VAT ID", with: "NL456789")
      expect(Strand.where(prog: "ValidateVat").count).to eq(1)
      expect(Strand.where(prog: "ValidateVat").first.stack.first["subject_id"]).to eq(billing_info.id)
    end

    it "does not schedule VAT validation when the tax id changes together with a change to a non-EU country" do
      billing_info.update(valid_vat: true)
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "US", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "US456789"}},
      ).at_least(:once)
      expect(customers_service).to receive(:update).with(billing_info.stripe_id, anything)
      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      select "United States", from: "Country"
      fill_in "VAT ID", with: "US 456-789"

      click_button "Update"

      expect(page.status_code).to eq(200)
      expect(page).to have_field("Country", with: "US")
      expect(page).to have_field("Tax ID", with: "US456789")
      expect(Strand.where(prog: "ValidateVat").all).to be_empty
      expect(billing_info.reload.valid_vat).to be_nil
    end

    it "can remove tax id" do
      billing_info.update(valid_vat: true)
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => nil}},
      ).at_least(:once)
      expect(customers_service).to receive(:update).with(billing_info.stripe_id, anything)

      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      fill_in "VAT ID", with: nil

      click_button "Update"

      expect(page.status_code).to eq(200)
      expect(page.find_field("VAT ID").value).to be_nil
      expect(Strand.where(prog: "ValidateVat").all).to be_empty
      expect(billing_info.reload.valid_vat).to be_nil
    end

    it "shows error if billing info update failed" do
      expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
        {"name" => "Old Inc.", "email" => "old@example.com", "address" => {"country" => "NL", "line1" => "Main Street 1"}, "metadata" => {"tax_id" => "123456"}},
      ).at_least(:once)
      expect(customers_service).to receive(:update).and_raise(Stripe::InvalidRequestError.new("Invalid email address:    test@test.com", "email"))

      visit "#{project.path}/billing"

      expect(page.title).to eq("Ubicloud - Project Billing")
      fill_in "Billing Email", with: "  test@test.com"

      click_button "Update"

      expect(page.status_code).to eq(400)
      expect(page).to have_flash_error("Invalid email address: test@test.com")
    end

    it "can add new payment method" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).exactly(4)
      expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"})).twice
      expect(payment_methods_service).to receive(:retrieve).with("pm_222222222").and_return(stripe_object("card" => {"brand" => "mastercard"}, "billing_details" => {})).twice
      # rubocop:disable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:create).with(
        hash_including(billing_address_collection: "auto"),
      ).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
      expect(payment_intents_service).to receive(:create).and_return(double(Stripe::PaymentIntent, status: "requires_capture", id: "pi_1234567890", amount: 100))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"payment_method" => "pm_222222222"})

      visit "#{project.path}/billing"

      click_link "Add Payment Method"

      expect(page.status_code).to eq(200)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(billing_info.payment_methods.count).to eq(2)
      expect(page).to have_content "Visa"
      expect(page).to have_content "Mastercard"
      expect(page).to have_flash_notice "Payment method added successfully. $#{PaymentMethod[stripe_id: "pm_222222222"].preauth_amount / 100} is authorized on your card for verification purposes. It's canceled already and depending on your bank, it may take up to two weeks to refund the money."
    end

    it "can copy billing address from new payment method when missing" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return(
        {"name" => "ACME Inc.", "address" => nil, "metadata" => {"company_name" => "Foo Company Name"}},
        {"name" => "ACME Inc.", "address" => nil, "metadata" => {"company_name" => "Foo Company Name"}},
        {"name" => "ACME Inc.", "address" => nil, "metadata" => {"company_name" => "Foo Company Name"}},
        {"name" => "ACME Inc.", "address" => {"country" => "US"}, "metadata" => {"company_name" => "Foo Company Name"}},
      ).exactly(4)
      expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"})).twice
      expect(payment_methods_service).to receive(:retrieve).with("pm_222222222").and_return(stripe_object("card" => {"brand" => "mastercard"}, "billing_details" => {"address" => {"country" => "US"}})).twice
      # rubocop:disable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:create).with(
        hash_including(billing_address_collection: "required"),
      ).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
      expect(payment_intents_service).to receive(:create).and_return(double(Stripe::PaymentIntent, status: "requires_capture", id: "pi_1234567890", amount: 100))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"payment_method" => "pm_222222222"})
      expect(customers_service).to receive(:update).with("cs_1234567890", hash_including(address: anything)).at_least(:once)

      visit "#{project.path}/billing"

      click_link "Add Payment Method"

      expect(page.status_code).to eq(200)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(billing_info.payment_methods.count).to eq(2)
      expect(page).to have_content "Visa"
      expect(page).to have_content "Mastercard"
      expect(page).to have_field("Country", with: "US")
    end

    it "shows error when checkout session does not exist" do
      expect(checkout_sessions_service).to receive(:retrieve).with("cs_invalid").and_raise(Stripe::InvalidRequestError.new("No such checkout.session: cs_invalid", "id"))

      visit "#{project.path}/billing/success?session_id=cs_invalid"

      expect(page.status_code).to eq(400)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(page).to have_flash_error("We couldn't add your payment method. Please try again or contact our support team at support@ubicloud.com.")
    end

    it "shows error when checkout session id is empty" do
      visit "#{project.path}/billing/success?session_id="

      expect(page.status_code).to eq(400)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(page).to have_flash_error("empty string provided for parameter session_id")
    end

    it "shows error when checkout session is not completed" do
      expect(checkout_sessions_service).to receive(:retrieve).with("cs_open").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"customer" => nil, "payment_method" => nil})

      visit "#{project.path}/billing/success?session_id=cs_open"

      expect(page.status_code).to eq(400)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(page).to have_flash_error("We couldn't add your payment method. Please try again or contact our support team at support@ubicloud.com.")
    end

    it "can't add fraud payment method" do
      fraud_payment_method = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pmi_1234567890", fraud: true, card_fingerprint: "cfg1234")
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).exactly(3)
      expect(payment_methods_service).to receive(:retrieve).with(fraud_payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"})).twice
      expect(payment_methods_service).to receive(:retrieve).with("pm_222222222").and_return(stripe_object("card" => {"brand" => "mastercard", "fingerprint" => "cfg1234"}))
      # rubocop:disable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:create).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/success?session_id=session_123"))
      # rubocop:enable RSpec/VerifiedDoubles
      expect(checkout_sessions_service).to receive(:retrieve).with("session_123").and_return({"setup_intent" => "st_123456790"})
      expect(setup_intents_service).to receive(:retrieve).with("st_123456790").and_return({"payment_method" => "pm_222222222"})

      visit "#{project.path}/billing"

      click_link "Add Payment Method"

      expect(page.status_code).to eq(400)
      expect(page.title).to eq("Ubicloud - Project Billing")
      expect(billing_info.payment_methods.count).to eq(1)
      expect(page).to have_content "Visa"
      expect(page).to have_flash_error("Payment method you added is labeled as fraud. Please contact support.")
    end

    it "raises not found when payment method not exists" do
      visit "#{project.path}/billing/payment-method/08s56d4kaj94xsmrnf5v5m3mav"

      expect(page.title).to eq("Ubicloud - ResourceNotFound")
      expect(page.status_code).to eq(404)
      expect(page).to have_content "ResourceNotFound"
    end

    it "raises not found when add payment method if project not exists" do
      visit "#{project.path}/billing/payment-method/create"

      expect(page.title).to eq("Ubicloud - ResourceNotFound")
      expect(page.status_code).to eq(404)
      expect(page).to have_content "ResourceNotFound"
    end

    it "can't delete last payment method" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
      expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"})).at_least(:once)

      visit "#{project.path}/billing"

      within("#payment-method-#{payment_method.ubid}") do
        expect(page).to have_no_content("Delete")
      end

      pm2 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1234567891")
      expect(payment_methods_service).to receive(:retrieve).with("pm_1234567891").and_return(stripe_object("card" => {"brand" => "visa"}))
      page.refresh
      pm2.this.delete(force: true)
      within("#payment-method-#{payment_method.ubid}") do
        click_button "Delete"
      end

      expect(page).to have_flash_error("You can't delete the last payment method of a project.")
      expect(billing_info.reload.payment_methods.count).to eq(1)
    end

    it "can delete payment method" do
      payment_method_2 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2222222222")
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {"company_name" => "ACME Inc."}}).at_least(:once)
      expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"})).at_least(:once)
      expect(payment_methods_service).to receive(:retrieve).with(payment_method_2.stripe_id).and_return(stripe_object("card" => {"brand" => "mastercard"})).at_least(:once)
      expect(payment_methods_service).to receive(:detach).with(payment_method.stripe_id)

      visit "#{project.path}/billing"

      within("#payment-method-#{payment_method.ubid}") do
        click_button "Delete"
      end
      expect(page).to have_flash_notice("Payment method deleted")
      expect(billing_info.reload.payment_methods.count).to eq(1)
    end

    it "returns 404 if payment method does not exist" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}})
      expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"}))
      payment_method_2 = PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2222222222")
      expect(payment_methods_service).to receive(:retrieve).with(payment_method_2.stripe_id).and_return(stripe_object("card" => {"brand" => "mastercard"})).at_least(:once)
      visit "#{project.path}/billing"
      payment_method.this.delete(force: true)

      within("#payment-method-#{payment_method.ubid}") do
        click_button "Delete"
      end
      expect(page.status_code).to eq(404)
    end

    describe "discount code with billing info" do
      before do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return(
          {"name" => "New Inc.", "address" => {"country" => "DE"}, "metadata" => {"tax_id" => "DE456789"}},
        ).at_least(:once)
      end

      it "can apply a valid discount code" do
        DiscountCode.create(code: "VALID_CODE", credit_amount: 33, expires_at: Time.now + 86400)
        visit "#{project.path}/billing"
        fill_in "Discount Code", with: "VALID_CODE"
        click_button "Apply"

        expect(page).to have_flash_notice "Discount code successfully applied."
        expect(page).to have_content "$33.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(33.00)
      end

      it "shows error for invalid discount code" do
        visit "#{project.path}/billing"
        fill_in "Discount Code", with: "INVALID_CODE"
        click_button "Apply"

        expect(page).to have_flash_error "Discount code not found."
        expect(page).to have_content "$0.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(0.00)
      end

      it "shows error when submitted without discount code" do
        visit "#{project.path}/billing"
        click_button "Apply"

        expect(page).to have_flash_error "Discount code not found."
        expect(page).to have_content "$0.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(0.00)
      end

      it "shows error for expired discount code" do
        DiscountCode.create(code: "EXPIRED_CODE", credit_amount: 33, expires_at: Time.now - 86400)
        visit "#{project.path}/billing"
        fill_in "Discount Code", with: "EXPIRED_CODE"
        click_button "Apply"

        expect(page).to have_flash_error "Discount code not found."
        expect(page).to have_content "$0.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(0.00)
      end

      it "shows error if discount code has already been applied" do
        used_discount_code = DiscountCode.create(code: "USED_CODE", credit_amount: 33, expires_at: Time.now + 86400)
        ProjectDiscountCode.create(project_id: project.id, discount_code_id: used_discount_code.id)
        visit "#{project.path}/billing"
        fill_in "Discount Code", with: "USED_CODE"
        click_button "Apply"

        expect(page).to have_flash_error "Discount code has already been applied to this project."
        expect(page).to have_content "$0.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(0.00)
      end
    end

    describe "discount code without billing info" do
      it "can create billing info if missing when adding a valid discount code" do
        DiscountCode.create(code: "VALID_CODE", credit_amount: 33, expires_at: Time.now + 86400)
        customer = {
          "id" => "test_customer",
          "name" => "ACME Inc.",
          "email" => "test@example.com",
          "address" => nil,
          "metadata" => {},
        }
        expect(customers_service).to receive(:create).and_return(customer).once
        expect(customers_service).to receive(:retrieve).with("test_customer").and_return(customer).once

        visit project.path

        within "#desktop-menu" do
          click_link "Billing"
        end

        visit "#{project.path}/billing"
        expect(project.billing_info_id).to be_nil
        fill_in "Discount Code", with: "VALID_CODE"
        click_button "Apply"

        expect(page).to have_flash_notice "Discount code successfully applied."
        expect(page).to have_content "$33.00"
        expect(project.active_resource_credits_dataset.sum(:amount).to_f).to eq(33.00)
        expect(project.reload.billing_info_id).not_to be_nil
      end

      it "shows error if the discount code is invalid without creating billing info" do
        visit "#{project.path}/billing"
        fill_in "Discount Code", with: "INVALID_CODE"
        click_button "Apply"

        expect(page).to have_flash_error "Discount code not found."
        expect(page).to have_content "Add new billing information"
        expect(project.billing_info_id).to be_nil
      end
    end

    describe "invoices" do
      let(:blob_storage_client) { Aws::S3::Client.new(stub_responses: true) }

      before do
        allow(Aws::S3::Client).to receive(:new).and_return(blob_storage_client)
        blob_storage_client.stub_responses(:get_object, "NoSuchKey")
      end

      def billing_record(begin_time, end_time)
        vm = create_vm
        BillingRecord.create(
          project_id: billing_info.project.id,
          resource_id: vm.id,
          resource_name: vm.name,
          span: Sequel::Postgres::PGRange.new(begin_time, end_time),
          billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"],
          amount: vm.vcpus,
        )
      end

      it "fetches billing info from Stripe once per page load" do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {}}).once
        vm = create_vm(project_id: project.id)
        BillingRecord.create(
          project_id: project.id,
          resource_id: vm.id,
          resource_name: vm.name,
          span: Sequel::Postgres::PGRange.new(Time.utc(2023, 6), nil),
          billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"],
          amount: vm.vcpus,
        )

        visit "#{project.path}/billing"

        expect(page.status_code).to eq(200)
      end

      it "list invoices of project" do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run
        invoice = Invoice.first

        visit "#{project.path}/billing"

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_content invoice.name

        invoice.content["cost"] = 123.45
        invoice.content["subtotal"] = 543.21
        invoice.this.update(content: invoice.content)
        page.refresh
        expect(page).to have_content("$123.45 ($543.21)")

        click_link invoice.name
      end

      it "show current usage details" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {"company_name" => "ACME Inc."}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        100.times do
          billing_record(Time.utc(2023, 6), Time.utc(2023, 6) + 10)
        end
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        invoice.update(status: "current")
        generator = InvoiceGenerator.new(bi.span.begin, bi.span.end, project_ids: [billing_info.project.id])
        allow(generator).to receive(:run).and_return([invoice])
        expect(InvoiceGenerator).to receive(:new).and_return(generator).at_least(:once)

        visit "#{project.path}/billing/invoice/current"

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - Current Usage Summary")
        expect(page).to have_content "Aggregated"
        expect(page).to have_content "40420 minutes"
        expect(page).to have_content "$31.10"
        expect(page.has_css?("#invoice-discount")).to be false
        expect(page.has_css?("#invoice-credit")).to be false

        content = invoice.content
        content["discounts"] = [{"name" => "Discount", "amount" => 1}]
        content["credits"] = [{"name" => "Credit", "amount" => 2}, {"name" => "Free Inference Tokens", "amount" => 3}]
        invoice.this.update(content:)

        page.refresh
        expect(find_by_id("invoice-discount").text).to eq "-$1.00"
        expect(find_by_id("invoice-credit").text).to eq "-$2.00"
        expect(find_by_id("invoice-free-inference-tokens").text).to eq "-$3.00"
        expect(page.has_css?("#invoice-exchange-rate")).to be false

        content["usd_to_eur_rate"] = 0.5
        invoice.this.update(content:)

        page.refresh
        expect(find_by_id("invoice-total-in-usd").text).to eq "$%0.02f" % content["cost"]
        expect(find_by_id("invoice-exchange-rate").text).to eq "1 USD = 0.5000 EUR"
        expect(find_by_id("invoice-total").text).to eq "€%0.02f" % (content["cost"] * 0.5)
      end

      it "shows the projected total and the usage chart on the current usage summary" do
        now = Time.utc(2026, 11, 15)
        allow(Time).to receive(:now).and_return(now)
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {}}).once
        br = billing_record(Time.utc(2026, 11), nil)
        sub = (br.amount * 672 * 60 * br.billing_rate["unit_price"]).round(3)
        cost = (sub + (sub * 0.21).round(3)).round(3)

        visit "#{project.path}/billing/invoice/current"

        expect(find_by_id("projected-total").text).to eq "Projected by November 30: #{"$%0.02f" % cost}"
        expect(find_by_id("projected-caption").text).to eq "If you keep running existing resources until the end of the month. Includes runner minutes and inference tokens used so far, but not future usage."

        data = JSON.parse(find_by_id("billing-usage-chart")["data-usage-chart"])
        expect(data["actual"].last[0]).to eq(now.to_i * 1000)
        expect("$%0.02f" % data["actual"].last[1]).to eq(find_by_id("invoice-subtotal").text)
        expect(data["projected"].last).to eq([Time.utc(2026, 12).to_i * 1000, sub.to_f])
        expect(data["cap_ms"]).to eq(Time.utc(2026, 11, 29).to_i * 1000)
        expect(find_by_id("billing-usage-caption").text).to eq("Before discounts, credits and VAT.")
      end

      it "shows the usage chart but no projected total when nothing keeps running" do
        allow(Time).to receive(:now).and_return(Time.utc(2026, 11, 15))
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {}}).once
        BillingRecord.create(
          project_id: project.id,
          resource_id: GithubRunner.generate_uuid,
          resource_name: "runner",
          span: Sequel::Postgres::PGRange.new(Time.utc(2026, 11, 2), Time.utc(2026, 11, 3)),
          billing_rate_id: BillingRate.from_resource_properties("GitHubRunnerMinutes", "standard-2", "global", false, BILLING_RATE_ACTIVE_AT)["id"],
          amount: 10_000,
        )

        visit "#{project.path}/billing/invoice/current"

        expect(page.has_css?("#projected-total")).to be false
        data = JSON.parse(find_by_id("billing-usage-chart")["data-usage-chart"])
        expect(data["projected"].last[1]).to eq(data["actual"].last[1])
        expect(data["cap_ms"]).to be_nil
        expect(find_by_id("billing-usage-caption").text).to eq("Before discounts, credits and VAT. After today: existing resources kept running until the end of the month, runner minutes and inference tokens as used so far.")
      end

      it "does not show the projected total before last month's invoice is saved" do
        allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 2))
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {}}).once
        billing_record(Time.utc(2026, 11, 25), nil)
        Invoice.create(project_id: project.id, content: {"invoice_version" => 2, "resources" => [], "subtotal" => 1.0, "discounts" => [], "credits" => [], "discount" => 0.0, "credit" => 0.0, "cost" => 1.0}, begin_time: Time.utc(2026, 10), end_time: Time.utc(2026, 11), invoice_number: "1", status: "paid")

        visit "#{project.path}/billing/invoice/current"

        expect(page.has_css?("#projected-total")).to be false
        expect(page.has_css?("#billing-usage-chart")).to be false
      end

      it "right-aligns the usage and amount headers" do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {}}).once
        billing_record(Time.utc(2023, 6), nil)

        visit "#{project.path}/billing/invoice/current"

        expect(find("th", text: "Resource")[:class]).to be_nil
        expect(find("th", text: "Description")[:class]).to be_nil
        expect(find("th", text: "Usage")[:class]).to eq "align-right"
        expect(find("th", text: "Amount")[:class]).to eq "align-right"
      end

      it "shows a named resource discount and credit on the per-item line" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        ResourceDiscount.create(project_id: billing_info.project.id, discount_percent: 20, active_from: Time.utc(2023, 6), name: "YC Discount")
        ResourceCredit.create(project_id: billing_info.project.id, amount: 3.50, active_from: Time.utc(2023, 6), name: "YC Credit")

        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        invoice.update(status: "current")
        generator = InvoiceGenerator.new(bi.span.begin, bi.span.end, project_ids: [billing_info.project.id])
        allow(generator).to receive(:run).and_return([invoice])
        expect(InvoiceGenerator).to receive(:new).and_return(generator).at_least(:once)

        visit "#{project.path}/billing/invoice/current"

        expect(page.status_code).to eq(200)
        expect(page).to have_content(/YC Discount \(-20\.0%\)/)
        expect(page).to have_content "YC Credit"
        expect(page).to have_content "-$3.500"
      end

      it "show current invoice when no usage" do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {}, "metadata" => {}}).at_least(:once)

        visit "#{project.path}/billing"

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_content "current"
        expect(page).to have_content "not finalized"

        click_link href: "#{project.path}/billing/invoice/current"
        expect(page).to have_content "Current Usage Summary"
        expect(page).to have_content "No resources"
        expect(page.has_css?("#billing-usage-chart")).to be false
      end

      it "list current invoice with last month usage" do
        expect(customers_service).to receive(:retrieve).with(billing_info.stripe_id).and_return({"name" => "John Doe", "address" => {"country" => "NL"}, "metadata" => {}}).at_least(:once)
        br_previous = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        br_current = billing_record(Time.utc(2023, 7), Time.utc(2023, 7, 15))
        invoice_previous = InvoiceGenerator.new(br_previous.span.begin, br_previous.span.end, save_result: true, eur_rate: 1.1).run.first
        invoice_current = InvoiceGenerator.new(br_current.span.begin, br_current.span.end, project_ids: [project.id]).run.first

        visit "#{project.path}/billing"

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_content "current"
        expect(page).to have_content "not finalized"
        expect(page).to have_content "$%0.02f" % invoice_current.content["cost"]
        expect(page).to have_content "$%0.02f" % invoice_previous.content["cost"].round(2)

        click_link href: "#{project.path}/billing/invoice/current"
        expect(page).to have_content "Current Usage Summary"
        expect(page).to have_content "$%0.02f" % invoice_current.content["cost"]
        expect(page).to have_content "less than $0.001"
      end

      it "show finalized invoice as PDF from US issuer without VAT" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {"company_name" => "Acme Inc.", "tax_id" => "123123123", "note" => "PO123123"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first

        visit "#{project.path}/billing"
        click_link invoice.name

        expect(page.response_headers["content-disposition"]).to match(/\Ainline; filename="Ubicloud-2023-06-[-\h]+-0001.pdf"/)
        expect(page.response_headers["content-type"]).to eq("application/pdf")
        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("Ubicloud Inc.")
        expect(text).to include("Acme Inc.")
        expect(text).not_to include("John Doe")
        expect(text).to include("test-vm")
        expect(text).not_to include("VAT")
        expect(text).to include("PO123123")
      end

      it "show finalized invoice as PDF from EU issuer with 21% VAT" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "DE"}, "metadata" => {"company_name" => ""}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 0.85).run.first

        visit "#{project.path}/billing"
        expect(page).to have_content "EU registered business can enter their VAT ID to remove VAT from future invoices."
        click_link invoice.name

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("Ubicloud B.V.")
        expect(text).to include("John Doe")
        expect(text).to include("test-vm")
        expect(text).to include("VAT (21%): (€5.53) $6.51")
      end

      it "show finalized invoice as PDF from EU issuer with reversed charge" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "DE"}, "metadata" => {"tax_id" => "123123123"}}).at_least(:once)
        billing_info.update(valid_vat: true)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first

        visit "#{project.path}/billing"
        expect(page).to have_content "VAT subject to reverse charge."
        expect(page).to have_no_content "could not be validated in the VIES database"
        click_link invoice.name

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("Ubicloud B.V.")
        expect(text).to include("test-vm")
        expect(text).to include("VAT subject to reverse charge")
      end

      it "warns when the entered VAT ID could not be validated" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "DE"}, "metadata" => {"tax_id" => "123123123"}}).at_least(:once)
        billing_info.update(valid_vat: false)

        visit "#{project.path}/billing"

        expect(page.status_code).to eq(200)
        expect(page).to have_content "The VAT ID you entered could not be verified in the VIES database."
      end

      it "show finalized invoice as PDF without bank transfer info" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "DE"}, "metadata" => {"tax_id" => "123123123"}}).at_least(:once)
        expect(payment_methods_service).to receive(:retrieve).with(payment_method.stripe_id).and_return(stripe_object("card" => {"brand" => "visa"}))

        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first

        visit "#{project.path}/billing"
        click_link invoice.name

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).not_to include("We kindly request you to remit the amount to")
        expect(text).not_to include("Beneficiary Ubicloud B.V.")
        expect(text).to include("Invoice date: #{invoice.created_at.strftime("%B %d, %Y")}")
        expect(text).to include("Due date: #{invoice.created_at.strftime("%B %d, %Y")}")
      end

      it "show finalized invoice as PDF with bank transfer info" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"country" => "DE"}, "metadata" => {"tax_id" => "123123123"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first

        visit "#{project.path}/billing"
        click_link invoice.name

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("We kindly request you to remit the amount to")
        expect(text).to include("Beneficiary Ubicloud B.V.")
        expect(text).to include(/Invoice date:\s+#{invoice.created_at.strftime("%B %d, %Y")}/)
        expect(text).to include(/Due date:\s+#{(invoice.created_at + 30 * 24 * 60 * 60).strftime("%B %d, %Y")}/)
      end

      it "show finalized invoice as PDF with old issuer info" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {"tax_id" => "123123123"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        invoice.content["issuer_info"].merge!("name" => nil, "tax_id" => "123123123", "in_eu_vat" => false)
        invoice.modified!(:content)
        invoice.save_changes

        visit "#{project.path}/billing/invoice/#{invoice.ubid}"

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("John Doe")
        expect(text).to include("test-vm")
        expect(text).to include("Tax ID: 123123123")
      end

      it "show persisted invoice PDF from blob storage" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {"company_name" => "ACME Inc.", "tax_id" => "123123123"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        pdf = invoice.generate_pdf
        blob_storage_client.stub_responses(:get_object, body: pdf)

        visit "#{project.path}/billing"
        click_link invoice.name

        expect(page.status_code).to eq(200)
        text = PDF::Reader.new(StringIO.new(page.body)).pages.map(&:text).join(" ")
        expect(text).to include("Ubicloud Inc.")
        expect(text).to include("ACME Inc.")
      end

      it "can pay unpaid invoice" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        # rubocop:disable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:create).with(
          hash_including(billing_address_collection: "auto"),
        ).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/invoice/#{invoice.ubid}/success?session_id=session_123"))
        # rubocop:enable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:retrieve).with("session_123", {expand: ["payment_intent"]}).and_return(stripe_object("customer" => "cs_1234567890", "metadata" => {"invoice" => invoice.ubid}, "payment_status" => "paid", "payment_intent" => {"id" => "pi_1234567890", "created" => 1760000000}))

        visit "#{project.path}/billing"

        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content "unpaid"
          click_button "Pay Now"
        end

        expect(page.status_code).to eq(200)
        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_flash_notice "Invoice #{invoice.invoice_number} paid successfully"
        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content "paid"
          expect(page).to have_no_content "Pay Now"
        end
        expect(invoice.reload.content.slice("payment_intent", "paid_at")).to eq("payment_intent" => "pi_1234567890", "paid_at" => "2025-10-09 08:53:20 UTC")
        expect(project.reload.reputation).to eq "verified"
      end

      it "does not process an invoice payment twice when the success page is revisited" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "email" => "billing@example.com", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        expect(checkout_sessions_service).to receive(:retrieve).with("session_123", {expand: ["payment_intent"]}).and_return(stripe_object("customer" => "cs_1234567890", "metadata" => {"invoice" => invoice.ubid}, "payment_status" => "paid", "payment_intent" => {"id" => "pi_1234567890", "created" => 1760000000})).twice
        expect(blob_storage_client).to receive(:put_object).once.and_call_original

        visit "#{project.path}/billing/invoice/#{invoice.ubid}/success?session_id=session_123"
        expect(page).to have_flash_notice "Invoice #{invoice.invoice_number} paid successfully"

        visit "#{project.path}/billing/invoice/#{invoice.ubid}/success?session_id=session_123"
        expect(page.status_code).to eq(200)
        expect(page).to have_flash_notice "Invoice #{invoice.invoice_number} paid successfully"
        expect(invoice.reload.status).to eq "paid"
      end

      it "can pay unpaid EUR invoice" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
        project.set_ff_invoice_in_eur(true)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 0.5).run.first
        # rubocop:disable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:create).with(
          hash_including(line_items: [hash_including(price_data: hash_including(currency: "eur", unit_amount: ((invoice.cost * 0.5).round(2) * 100).round))]),
        ).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/invoice/#{invoice.ubid}/success?session_id=session_123"))
        # rubocop:enable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:retrieve).with("session_123", {expand: ["payment_intent"]}).and_return(stripe_object("customer" => "cs_1234567890", "metadata" => {"invoice" => invoice.ubid}, "payment_status" => "paid", "payment_intent" => {"id" => "pi_1234567890", "created" => 1760000000}))

        visit "#{project.path}/billing"

        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content invoice.total_humanized
          expect(invoice.total_humanized).to start_with("€")
          click_button "Pay Now"
        end

        expect(page).to have_flash_notice "Invoice #{invoice.invoice_number} paid successfully"
      end

      it "fails if the invoice id doesn’t match the invoice id in the checkout session" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first
        # rubocop:disable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:create).with(
          hash_including(billing_address_collection: "auto"),
        ).and_return(double(Stripe::Checkout::Session, url: "#{project.path}/billing/invoice/#{invoice.ubid}/success?session_id=session_123")).at_least(:once)
        # rubocop:enable RSpec/VerifiedDoubles
        expect(checkout_sessions_service).to receive(:retrieve).with("session_123", {expand: ["payment_intent"]}).and_return(stripe_object("metadata" => {"invoice" => "1vvc31wac0za4gx65xd6mt2a42"}, "payment_status" => "paid"))

        visit "#{project.path}/billing"

        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content "unpaid"
          click_button "Pay Now"
        end

        expect(page.status_code).to eq(400)
        expect(page.title).to eq("Ubicloud - Project Billing")
        expect(page).to have_flash_error "Invoice payment was not successful"

        expect(checkout_sessions_service).to receive(:retrieve).with("session_123", {expand: ["payment_intent"]}).and_raise(Stripe::InvalidRequestError.new("No such checkout session", "id"))

        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content "unpaid"
          click_button "Pay Now"
        end

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error "We couldn't validate your payment. If you think this is a mistake, please reach out to our support team at support@ubicloud"
      end

      it "fails if invoice already paid" do
        expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "address" => {"line1" => "Some Rd", "country" => "NL"}, "metadata" => {"company_name" => "Foo Company Name"}}).at_least(:once)
        bi = billing_record(Time.utc(2023, 6), Time.utc(2023, 7))
        invoice = InvoiceGenerator.new(bi.span.begin, bi.span.end, save_result: true, eur_rate: 1.1).run.first

        visit "#{project.path}/billing"

        invoice.update(status: "paid")
        within("#invoice-#{invoice.ubid}") do
          expect(page).to have_content "unpaid"
          click_button "Pay Now"
        end

        expect(page.status_code).to eq(400)
        expect(page).to have_flash_error "Invoice is not payable"
      end

      it "raises not found when invoice not exists" do
        visit "#{project.path}/billing/invoice/1vfp96nprnxe7gneajmxn5ncnh"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "usage alerts" do
      before do
        @alert1 = UsageAlert.create(project_id: project.id, user_id: user.id, name: "alert-1", limit: 101)
        UsageAlert.create(project_id: project_wo_permissions.id, user_id: user.id, name: "alert-2", limit: 100)
      end

      it "can list usage alerts" do
        visit "#{project.path}/billing"
        expect(page).to have_content "alert-1"
        expect(page).to have_no_content "alert-2"
      end

      it "can create usage alert" do
        visit "#{project.path}/billing"
        fill_in "alert_name", with: "alert-3"
        fill_in "limit", with: 200, id: "limit"
        click_button "Add"

        expect(page).to have_content "alert-3"
      end

      it "shows error for invalid usage alert" do
        visit "#{project.path}/billing"
        fill_in "alert_name", with: "alert-3"
        click_button "Add"
        expect(page).to have_flash_error "Value must be an integer greater than 0 for parameter limit"

        fill_in "limit", with: 0, id: "limit"
        click_button "Add"
        expect(page).to have_flash_error "Value must be an integer greater than 0 for parameter limit"
      end

      it "shows error for missing usage alert name" do
        visit "#{project.path}/billing"
        fill_in "limit", with: 200, id: "limit"
        click_button "Add"
        expect(page).to have_flash_error "empty string provided for parameter alert_name"
      end

      it "can delete usage alert" do
        visit "#{project.path}/billing"
        expect(page).to have_content "alert-1"

        within("#alert-#{project.usage_alerts.first.ubid}") do
          click_button "Remove"
        end
        expect(page).to have_flash_notice "Usage alert alert-1 is deleted."
        expect(@alert1.exists?).to be false
      end

      it "returns 404 if usage alert not found" do
        visit project.path + "/billing"
        expect(page).to have_content "alert-1"

        alert_ubid = project.usage_alerts.first.ubid
        project.usage_alerts.first.destroy

        within("#alert-#{alert_ubid}") do
          click_button "Remove"
        end

        expect(page.status_code).to eq(404)
      end

      it "does not delete a cutoff row through the usage alert route" do
        visit "#{project.path}/billing"
        expect(page).to have_content "alert-1"

        cutoff = @alert1.update(cutoff: true)

        within("#alert-#{cutoff.ubid}") do
          click_button "Remove"
        end

        expect(page.status_code).to eq(404)
        expect(cutoff).to exist
      end

      it "can create, update, and remove spending cutoff" do
        visit "#{project.path}/billing"
        expect(page).to have_no_button "Remove Cutoff"
        fill_in "Cutoff Limit", with: 300
        click_button "Add Cutoff"
        expect(page).to have_flash_notice "Created spending cutoff"
        cutoff_alert = project.usage_alerts_dataset.first(cutoff: true)
        expect(cutoff_alert.limit).to eq 300
        expect(page).to have_no_css "#alert-#{cutoff_alert.ubid}"
        expect(page).to have_css "#alert-#{@alert1.ubid}"
        expect(find_by_id("cutoff_limit").value).to eq "300"

        fill_in "Cutoff Limit", with: 400
        click_button "Update Cutoff"
        expect(page).to have_flash_notice "Updated spending cutoff"
        expect(cutoff_alert.reload.limit).to eq 400
        expect(project.usage_alerts_dataset.where(cutoff: true).count).to eq 1
        expect(find_by_id("cutoff_limit").value).to eq "400"

        click_button "Remove Cutoff"
        expect(page).to have_flash_notice "Removed spending cutoff"
        expect(cutoff_alert.exists?).to be false
        expect(@alert1.exists?).to be true
        expect(page).to have_button "Add Cutoff"
      end

      it "shows when the project hit the spending cutoff" do
        visit "#{project.path}/billing"
        expect(page).to have_content "The spending cutoff is checked every 5-10 minutes."
        expect(page).to have_no_content "This project hit the spending cutoff"

        cutoff_at = Time.now.utc.round
        project.update(cutoff_at:)
        visit "#{project.path}/billing"
        expect(page).to have_content "This project hit the spending cutoff at #{cutoff_at}."
        expect(page).to have_no_content "The spending cutoff is checked every 5-10 minutes."
      end

      it "clears project cutoff when increasing spending cutoff above current usage" do
        cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true, last_triggered_at: Time.now)
        project.update(cutoff_at: Time.now)

        visit "#{project.path}/billing"
        fill_in "Cutoff Limit", with: 200
        click_button "Update Cutoff"
        expect(page).to have_flash_notice "Updated spending cutoff"
        expect(cutoff_alert.reload.limit).to eq 200
        now = Time.now.utc
        expect(cutoff_alert.last_triggered_at).to be < Time.utc(now.year, now.month)
        expect(project.reload.cutoff_at).to be_nil
      end

      it "does not clear project cutoff when current usage still exceeds limit after increase" do
        last_triggered_at = Time.now.round
        cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 1, cutoff: true, last_triggered_at:)
        cutoff_at = Time.now.round
        project.update(cutoff_at:)
        now = Time.now.utc
        vm = create_vm(project_id: project.id)
        BillingRecord.create(
          project_id: project.id,
          resource_id: vm.id,
          resource_name: vm.name,
          span: Sequel::Postgres::PGRange.new(Time.utc(now.year, now.month), nil),
          billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false)["id"],
          amount: 10000,
        )
        content = project.current_invoice(since: Time.utc(now.year, now.month)).content
        expect(content["subtotal"] - content["discount"]).to be >= 2

        visit "#{project.path}/billing"
        fill_in "Cutoff Limit", with: 2
        click_button "Update Cutoff"
        expect(page).to have_flash_notice "Updated spending cutoff"
        expect(cutoff_alert.reload.limit).to eq 2
        expect(cutoff_alert.last_triggered_at).to eq last_triggered_at
        expect(project.reload.cutoff_at).to eq cutoff_at
      end

      it "does not clear project cutoff when decreasing spending cutoff" do
        cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 200, cutoff: true)
        cutoff_at = Time.now.round
        project.update(cutoff_at:)

        visit "#{project.path}/billing"
        fill_in "Cutoff Limit", with: 100
        click_button "Update Cutoff"
        expect(page).to have_flash_notice "Updated spending cutoff"
        expect(cutoff_alert.reload.limit).to eq 100
        expect(project.reload.cutoff_at).to eq cutoff_at
      end

      it "clears project cutoff when removing spending cutoff" do
        cutoff_alert = UsageAlert.create(project_id: project.id, user_id: user.id, name: "-", limit: 100, cutoff: true)
        project.update(cutoff_at: Time.now)

        visit "#{project.path}/billing"
        click_button "Remove Cutoff"
        expect(page).to have_flash_notice "Removed spending cutoff"
        expect(cutoff_alert.exists?).to be false
        expect(project.reload.cutoff_at).to be_nil
      end

      it "does nothing when submitting spending cutoff without limit if there is no current cutoff" do
        visit "#{project.path}/billing"
        fill_in "Cutoff Limit", with: ""
        click_button "Add Cutoff"
        expect(page).to have_current_path "#{project.path}/billing"
        expect(page).to have_no_css "#flash-notice"
        expect(project.usage_alerts_dataset.where(cutoff: true).count).to eq 0
      end

      it "updates the spending cutoff set by another member and takes ownership" do
        other_user = create_account("other@example.com", with_project: false)
        cutoff_alert = UsageAlert.create(project_id: project.id, user_id: other_user.id, name: "-", limit: 100, cutoff: true)

        visit "#{project.path}/billing"
        expect(find_by_id("cutoff_limit").value).to eq "100"

        fill_in "Cutoff Limit", with: 400
        click_button "Update Cutoff"

        expect(page).to have_flash_notice "Updated spending cutoff"
        expect(project.usage_alerts_dataset.where(cutoff: true).select_map([:id, :user_id, :limit])).to eq [[cutoff_alert.id, user.id, 400]]
      end
    end
  end
end

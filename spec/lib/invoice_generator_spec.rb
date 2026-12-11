# frozen_string_literal: true

# rubocop:disable RSpec/NoExpectationExample
RSpec.describe InvoiceGenerator do
  def generate_billing_record(project, resource, span, amount = 5000)
    case resource
    when Vm
      vm = resource
      billing_rate_id = BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"]
      amount = vm.vcpus
      name = vm.name
    when GithubRunner
      gr = resource
      billing_rate_id = BillingRate.from_resource_properties("GitHubRunnerMinutes", gr.label_data["vm_size"], "global", false, BILLING_RATE_ACTIVE_AT)["id"]
      name = "foo"
    when InferenceEndpoint
      billing_rate_id = BillingRate.from_resource_properties("InferenceTokens", resource.model_name, "global")["id"]
      name = resource.name
    end

    BillingRecord.create(
      project_id: project.id,
      resource_id: resource.id,
      resource_name: name,
      span:,
      billing_rate_id:,
      amount:,
    )
  end

  def create_wildcard_discount(project, percent, name: "Test Discount")
    ResourceDiscount.create(project_id: project.id, discount_percent: percent, active_from: Time.utc(2023, 5), name:)
  end

  def create_wildcard_credit(project, amount, name: "Test Credit")
    ResourceCredit.create(project_id: project.id, amount:, active_from: Time.utc(2023, 5), name:)
  end

  def create_prepayment(project, amount, created_at: Time.utc(2023, 6, 10))
    Prepayment.create(project_id: project.id, name: "Prepaid cache storage for test/repo", amount:, stripe_payment_intent_id: "pi_#{SecureRandom.hex(8)}", created_at:)
  end

  def check_invoice_for_single_vm(invoices, project, vm, duration, begin_time, expected_vat_info: nil)
    expect(invoices.count).to eq(1)
    expected_issuer = if expected_vat_info
      {
        "name" => "Ubicloud B.V.",
        "address" => "Turfschip 267",
        "country" => "NL",
        "city" => "Amstelveen",
        "postal_code" => "1186 XK",
        "tax_id" => "NL864651442B01",
        "trade_id" => "88492729",
        "in_eu_vat" => true,
      }
    else
      {
        "name" => "Ubicloud Inc.",
        "address" => "310 Santa Ana Avenue",
        "country" => "US",
        "city" => "San Francisco",
        "state" => "CA",
        "postal_code" => "94127",
      }
    end

    expected_billing_info = project.billing_info&.stripe_data&.merge({
      "id" => project.billing_info.id,
      "ubid" => project.billing_info.ubid,
      "in_eu_vat" => !!expected_vat_info,
    })

    br = BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)
    duration_mins = [672 * 60, (duration / 60).ceil].min
    expected_cost = (vm.vcpus * duration_mins * br["unit_price"]).round(3)
    expected_resources = [{
      "resource_id" => vm.id,
      "resource_name" => vm.name,
      "line_items" => [{
        "location" => br["location"],
        "resource_type" => "VmVCpu",
        "resource_family" => vm.family,
        "description" => "standard-#{vm.vcpus} Virtual Machine",
        "amount" => vm.vcpus.to_f,
        "duration" => duration_mins,
        "cost" => expected_cost,
        "begin_time" => begin_time.utc.to_s,
        "unit_price" => br["unit_price"],
      }],
      "cost" => expected_cost,
    }]
    actual_content = invoices.first.content
    [
      ["project_id", project.id],
      ["project_name", project.name],
      ["billing_info", expected_billing_info],
      ["issuer_info", expected_issuer],
      ["vat_info", expected_vat_info],
      ["resources", expected_resources],
      ["subtotal", expected_cost],
      ["discount", 0],
      ["credit", 0],
      ["cost", (expected_cost + expected_vat_info&.fetch("amount", 0).to_f).round(3)],
      ["invoice_version", InvoiceGenerator::CURRENT_INVOICE_VERSION],
    ].each do |key, expected|
      expect(actual_content[key]).to eq(expected)
    end
  end

  let(:p1) {
    Account.create(email: "auth1@example.com")
    Project.create(name: "cool-project")
  }
  let(:vm1) { create_vm }
  let(:ps) { Prog::Vnet::SubnetNexus.assemble(p1.id, name: "dummy-ps-1", location_id: Location::HETZNER_FSN1_ID).subject }
  let(:lb) { Prog::Vnet::LoadBalancerNexus.assemble(ps.id, name: "dummy-lb-1", src_port: 80, dst_port: 80, health_check_endpoint: "/up") }
  let(:ie1) { InferenceEndpoint.create(name: "ie1", model_name: "test-model", project_id: p1.id, is_public: true, visible: true, location_id: Location::HETZNER_FSN1_ID, vm_size: "size", replica_count: 1, boot_image: "image", storage_volumes: [], engine_params: "", engine: "vllm", private_subnet_id: ps.id, load_balancer_id: lb.id) }

  let(:day) { 24 * 60 * 60 }
  let(:begin_time) { Time.utc(2023, 6) }
  let(:end_time) { Time.utc(2023, 7) }

  it "fails if eur_rate not provided while saving result" do
    expect { described_class.new(begin_time, end_time, save_result: true).run }.to raise_error(ArgumentError, "eur_rate must be provided when save_result is true")
  end

  it "fails if billing_info is provided without a single project" do
    expect {
      described_class.new(begin_time, end_time, project_ids: [p1.id, "other"], billing_info: BillingInfo.new)
    }.to raise_error(ArgumentError, "billing_info can only be used when generating an invoice for a single project")
  end

  it "does not generate invoice for billing record that started and terminated before this billing window" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 150 * day, begin_time - 90 * day))
    invoices = described_class.new(begin_time, end_time).run
    expect(invoices.count).to eq(0)
  end

  it "generates invoice for billing record started before this billing window and not terminated yet" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day)
  end

  it "generates invoice for billing record started before this billing window and terminated in the future" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day)
  end

  it "generates invoice for billing record started before this billing window and terminated before end of it" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, begin_time + 15 * day))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 15 * day, begin_time - 90 * day)
  end

  it "generates invoice for billing record started in this billing window and not terminated yet" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time + 5 * day, nil))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 25 * day, begin_time + 5 * day)
  end

  it "generates invoice for billing record started in this billing window and terminated in the future" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time + 5 * day, end_time + 90 * day))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 25 * day, begin_time + 5 * day)
  end

  it "generates invoice for billing record started in this billing window and terminated before end of it" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time + 5 * day, begin_time + 15 * day))
    invoices = described_class.new(begin_time, end_time).run
    check_invoice_for_single_vm(invoices, p1, vm1, 10 * day, begin_time + 5 * day)
  end

  it "does not generate invoice for billing record started in a future billing window" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(end_time + 5 * day, end_time + 15 * day))
    invoices = described_class.new(begin_time, end_time).run
    expect(invoices.count).to eq(0)
  end

  it "caps combined duration across records sharing a (resource_id, slot) tag" do
    billing_rate_id = BillingRate.from_resource_properties("VmVCpu", vm1.family, vm1.location.name, false, BILLING_RATE_ACTIVE_AT)["id"]
    BillingRecord.create(
      project_id: p1.id, resource_id: vm1.id, resource_name: vm1.name,
      billing_rate_id:, amount: vm1.vcpus,
      span: Sequel::Postgres::PGRange.new(begin_time, begin_time + 15 * day),
      resource_tags: {"slot" => "primary-vcpu"},
    )
    BillingRecord.create(
      project_id: p1.id, resource_id: vm1.id, resource_name: vm1.name,
      billing_rate_id:, amount: vm1.vcpus,
      span: Sequel::Postgres::PGRange.new(begin_time + 15 * day, begin_time + 30 * day),
      resource_tags: {"slot" => "primary-vcpu"},
    )

    invoices = described_class.new(begin_time, end_time).run
    line_items = invoices.first.content["resources"].first["line_items"]
    total_duration = line_items.sum { it["duration"] }
    expect(total_duration).to eq(672 * 60)
  end

  context "when project has billing info" do
    let(:customers_service) { instance_double(Stripe::CustomerService) }

    before do
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)
      allow(StripeClient).to receive(:customers).and_return(customers_service)
    end

    it "charges no VAT for non-EU customer" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day)
    end

    it "charges 21% VAT for Dutch customer with tax id" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "NL"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 6.509, "eur_rate" => 0.85, "rate" => 21, "reversed" => false})
    end

    it "charges VAT on the prepaid usage and subtracts the prepayment from the amount due" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "NL"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)
      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      prepayment = create_prepayment(p1, 10)

      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 6.509, "eur_rate" => 0.85, "rate" => 21, "reversed" => false})
      expect(invoices.first.content["prepayments"]).to eq([{"id" => prepayment.id, "name" => "Prepaid cache storage for test/repo", "amount" => 10.0}])
    end

    it "charges 21% VAT for Dutch customer without tax id" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {}, "address" => {"line1" => "123 Main St", "country" => "NL"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 6.509, "eur_rate" => 0.85, "rate" => 21, "reversed" => false})
    end

    it "reverse charges VAT for non-Dutch EU customer with validated tax id" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890", valid_vat: true).id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"rate" => 0, "reversed" => true})
    end

    it "charges VAT for non-Dutch EU customer whose tax id failed validation" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890", valid_vat: false).id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 6.509, "eur_rate" => 0.85, "rate" => 21, "reversed" => false})
    end

    it "charges 21% VAT for non-Dutch EU customer without tax id until threshold" do
      expect(Config).to receive(:annual_non_dutch_eu_sales_exceed_threshold).and_return(false)
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 6.509, "eur_rate" => 0.85, "rate" => 21, "reversed" => false})
    end

    it "charges local VAT for non-Dutch EU customer without tax id if threshold exceeds" do
      expect(Config).to receive(:annual_non_dutch_eu_sales_exceed_threshold).and_return(true)
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoices = described_class.new(begin_time, end_time, eur_rate: 0.85).run
      check_invoice_for_single_vm(invoices, p1, vm1, 30 * day, begin_time - 90 * day, expected_vat_info: {"amount" => 5.889, "eur_rate" => 0.85, "rate" => 19, "reversed" => false})
    end

    it "charges no VAT if the total is less than minimum invoice charge threshold" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time, begin_time + 0.2 * day), 2)
      invoices = described_class.new(begin_time, end_time).run
      expect(invoices.first.content["vat_info"]).to be_nil
    end

    it "charges no VAT if the address is missing" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {}, "address" => nil}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time, begin_time + 0.5 * day), 2)
      invoices = described_class.new(begin_time, end_time).run
      expect(invoices.first.content["vat_info"]).to be_nil
    end

    it "uses US bank info for transfer when no payment method" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud Inc.")
    end

    it "uses EU bank info for transfer when no payment method" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "NL"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud B.V.")
    end

    it "uses EUR bank info for transfer and saves USD to EUR rate if project uses EUR invoices" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)
      p1.set_ff_invoice_in_eur(true)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 0.9).run.first
      expect(invoice.content["usd_to_eur_rate"]).to eq(0.9)
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud B.V.")
      expect(invoice.content["bank_transfer_info"]["IBAN"]).to eq("NL30REVO6759811127")
      expect(invoice.content["bank_transfer_info"]).not_to have_key("Intermediary BIC")
      expect(invoice.content["issuer_info"]["name"]).to eq("Ubicloud B.V.")
    end

    it "uses Inc. as issuer and for bank info if billing info invoice_from is inc, even for EU customers" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "NL"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890", invoice_from: "inc").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content["issuer_info"]["name"]).to eq("Ubicloud Inc.")
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud Inc.")
      expect(invoice.content["vat_info"]).to be_nil
    end

    it "does not apply VAT for EU customers with a non-Dutch VAT number if billing info invoice_from is inc" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "DE123456"}, "address" => {"line1" => "123 Main St", "country" => "DE"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890", invoice_from: "inc", valid_vat: true).id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content["issuer_info"]["name"]).to eq("Ubicloud Inc.")
      expect(invoice.content["vat_info"]).to be_nil
    end

    it "uses B.V. as issuer and for bank info if billing info invoice_from is bv, even for non-EU customers" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890", invoice_from: "bv").id)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content["issuer_info"]["name"]).to eq("Ubicloud B.V.")
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud B.V.")
      expect(invoice.content["bank_transfer_info"]["Intermediary BIC"]).to eq("CHASGB2L")
      expect(invoice.content["vat_info"]).to be_nil
    end

    it "uses USD if project uses EUR invoices but eur_rate is not provided" do
      expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "ACME Inc.", "metadata" => {"tax_id" => "123456"}, "address" => {"line1" => "123 Main St", "country" => "US"}}).at_least(:once)
      p1.update(billing_info_id: BillingInfo.create(stripe_id: "cs_1234567890").id)
      p1.set_ff_invoice_in_eur(true)

      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
      invoice = described_class.new(begin_time, end_time).run.first
      expect(invoice.content).not_to have_key("usd_to_eur_rate")
      expect(invoice.content["bank_transfer_info"]["Beneficiary"]).to eq("Ubicloud Inc.")
    end
  end

  it "generates invoice for a single project" do
    p2 = Project.create(name: "cool-project")
    vm2 = create_vm

    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time, end_time))
    generate_billing_record(p2, vm2, Sequel::Postgres::PGRange.new(begin_time, end_time))

    invoices = described_class.new(begin_time, end_time, project_ids: [p1.id]).run
    expect(invoices.count).to eq(1)
  end

  it "creates invoice record in the database only if save_result is set" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
    described_class.new(begin_time, end_time, save_result: false).run
    expect(Invoice.count).to eq(0)

    described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run
    expect(Invoice.count).to eq(1)

    expect(Invoice.first.invoice_number).to eq("#{begin_time.strftime("%y%m")}-#{p1.id[-10..]}-0001")
  end

  it "handles discounts" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    cost_before, discount_before = described_class.new(begin_time, end_time).run.first.content.values_at("cost", "discount")
    create_wildcard_discount(p1, 10)
    invoice = described_class.new(begin_time, end_time).run.first.content
    cost_after, discount_after = invoice.values_at("cost", "discount")

    expect(cost_after).to eq((cost_before * 0.9).round(3))
    expect(discount_before).to eq(0)
    expect(discount_after).to eq((cost_before * 0.1).round(3))
    expect(invoice["discounts"]).to eq([{"name" => "Test Discount", "amount" => discount_after}])
  end

  it "handles credits" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    cost_before, credit_before = described_class.new(begin_time, end_time).run.first.content.values_at("cost", "credit")
    resource_credit = create_wildcard_credit(p1, 10)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    cost_after, credit_after = invoice.values_at("cost", "credit")

    expect(cost_after).to eq((cost_before - 10).round(3))
    expect(credit_before).to eq(0)
    expect(credit_after).to eq(10)
    expect(invoice["credits"]).to eq([{"name" => "Test Credit", "amount" => 10.0}])
    expect(resource_credit.reload.amount).to eq(0)
  end

  it "keeps the prepaid usage in the total and consumes the prepayment" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
    cost = described_class.new(begin_time, end_time).run.first.content["cost"]
    prepayment = create_prepayment(p1, 10)

    content = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    expect(content["cost"]).to eq(cost)
    expect(content["credit"]).to eq(0)
    expect(content["prepayments"]).to eq([{"id" => prepayment.id, "name" => "Prepaid cache storage for test/repo", "amount" => 10.0}])
    expect(prepayment.reload.amount).to eq(0)
    expect(prepayment.initial_amount).to eq(10)
  end

  it "uses prepayments in payment order up to the total and keeps the rest" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, nil))
    cost = described_class.new(begin_time, end_time).run.first.content["cost"]
    first = create_prepayment(p1, (cost - 1).round(2), created_at: begin_time - 20 * day)
    second = create_prepayment(p1, 5)
    third = create_prepayment(p1, 5, created_at: begin_time + 20 * day)
    later = create_prepayment(p1, 5, created_at: end_time)

    content = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    expect(content["prepayments"].map { it["id"] }).to eq([first.id, second.id])
    expect(content["prepayments"].sum { it["amount"] }.round(3)).to eq(cost)
    expect(first.reload.amount).to eq(0)
    expect(second.reload.amount).to eq((5 - cost + (cost - 1).round(2)).round(3))
    expect(third.reload.amount).to eq(5)
    expect(later.reload.amount).to eq(5)
  end

  it "does not consume a scoped resource credit that does not match any line item" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    resource_credit = ResourceCredit.create(project_id: p1.id, resource_type: "InferenceTokens", amount: 10, active_from: Time.utc(2023, 5), name: "Unused Credit")

    invoice = described_class.new(begin_time, end_time).run.first.content

    expect(invoice["credit"]).to eq(0)
    expect(invoice["credits"]).to eq([])
    expect(resource_credit.reload.amount).to eq(10)
  end

  it "handles discounts and credits at the same time" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    before = described_class.new(begin_time, end_time).run.first.content
    create_wildcard_discount(p1, 10)
    resource_credit = create_wildcard_credit(p1, 10)
    after = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    expect(after["cost"]).to eq((before["cost"] * 0.9 - 10).round(3))
    expect(after["discount"]).to eq((before["cost"] * 0.1).round(3))
    expect(after["credit"]).to eq(10)
    expect(resource_credit.reload.amount).to eq(0)
  end

  it "handles github runner credit only" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    invoice = described_class.new(begin_time, end_time).run.first.content

    expect(invoice["cost"]).to eq(invoice["subtotal"] - 2.5)
    expect(invoice["credit"]).to eq(2.5)

    line_item = invoice["resources"].first["line_items"].first
    expect(line_item["credits"]).to eq([{"name" => "GitHub Runner Credit", "amount" => 2.5}])
  end

  it "handles project and github runner credits together" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    before = described_class.new(begin_time, end_time).run.first.content
    create_wildcard_discount(p1, 10)
    resource_credit = create_wildcard_credit(p1, 10)
    after = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    expect(before["cost"]).to eq(before["subtotal"].round(3) - 2.5)
    expect(after["cost"]).to eq((before["subtotal"] * 0.9 - 12.5).round(3))
    expect(after["discount"]).to eq((before["subtotal"] * 0.1).round(3))
    expect(after["credit"]).to eq(12.5)
    expect(resource_credit.reload.amount).to eq(0)
  end

  it "handles full discount and github runner credits together" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    create_wildcard_discount(p1, 100)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    expect(invoice["cost"]).to eq(0)
  end

  it "applies github runner credit before a github-scoped resource credit" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    github_rate = BillingRate.from_resource_properties("GitHubRunnerMinutes", github_runner.label_data["vm_size"], "global", false, BILLING_RATE_ACTIVE_AT)["unit_price"]
    github_cost = (5000 * github_rate).round(3)
    resource_credit = ResourceCredit.create(project_id: p1.id, resource_type: "GitHubRunnerMinutes", amount: github_cost, active_from: Time.utc(2023, 5), name: "GitHub Minutes Credit")

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    github_line_item = invoice["resources"].find { it["line_items"].first["resource_type"] == "GitHubRunnerMinutes" }["line_items"].first
    consumed = (github_cost - 2.5).round(3)

    expect(invoice["github_credit"]).to eq(2.5)
    expect(invoice["credits"]).to eq([
      {"name" => "GitHub Runner Credit", "amount" => 2.5},
      {"name" => "GitHub Minutes Credit", "amount" => consumed},
    ])
    expect(invoice["credit"]).to eq(github_cost)
    expect(github_line_item["credits"]).to eq([
      {"name" => "GitHub Runner Credit", "amount" => 2.5},
      {"name" => "GitHub Minutes Credit", "amount" => consumed},
    ])
    expect(invoice["cost"]).to eq((invoice["subtotal"] - github_cost).round(3))
    expect(resource_credit.reload.amount.to_f).to eq(2.5)
  end

  it "applies github runner credit before a wildcard resource credit" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

    github_rate = BillingRate.from_resource_properties("GitHubRunnerMinutes", github_runner.label_data["vm_size"], "global", false, BILLING_RATE_ACTIVE_AT)["unit_price"]
    github_cost = (5000 * github_rate).round(3)
    resource_credit = create_wildcard_credit(p1, 100)

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    consumed = (github_cost - 2.5).round(3)

    expect(invoice["github_credit"]).to eq(2.5)
    expect(invoice["credits"]).to eq([
      {"name" => "GitHub Runner Credit", "amount" => 2.5},
      {"name" => "Test Credit", "amount" => consumed},
    ])
    expect(invoice["cost"]).to eq(0)
    expect(resource_credit.reload.amount.to_f).to eq((100 - consumed).round(3))
  end

  it "does not consume a resource credit when github runner credit covers all github usage" do
    github_runner = GithubRunner.create(label: "ubicloud", repository_name: "my-repo")
    generate_billing_record(p1, github_runner, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day), 100)

    github_rate = BillingRate.from_resource_properties("GitHubRunnerMinutes", github_runner.label_data["vm_size"], "global", false, BILLING_RATE_ACTIVE_AT)["unit_price"]
    github_cost = (100 * github_rate).round(3)
    resource_credit = ResourceCredit.create(project_id: p1.id, resource_type: "GitHubRunnerMinutes", amount: 10, active_from: Time.utc(2023, 5), name: "GitHub Minutes Credit")

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    expect(github_cost).to be < 2.5
    expect(invoice["github_credit"]).to eq(github_cost)
    expect(invoice["credits"]).to eq([{"name" => "GitHub Runner Credit", "amount" => github_cost}])
    expect(invoice["cost"]).to eq(0)
    expect(resource_credit.reload.amount.to_f).to eq(10)
  end

  it "handles inference quota when not used up" do
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 100000)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    expect(invoice["free_inference_tokens_credit"]).to eq(100000 * billing_rate)
    expect(invoice["cost"]).to eq(0)

    line_item = invoice["resources"].first["line_items"].first
    expect(line_item["credits"]).to eq([{"name" => "Free Inference Tokens", "amount" => (100000 * billing_rate).round(3)}])
  end

  it "handles inference quota when used up" do
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time + day, begin_time.to_date.to_time + 2 * day), 600000)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    free_inference_tokens = FreeQuota.free_quotas["inference-tokens"]["value"]
    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    expect(free_inference_tokens).to eq(500000)
    expect(billing_rate).to eq(0.0000000500)
    expect(invoice["free_inference_tokens_credit"]).to eq((free_inference_tokens * billing_rate).round(3))
    expect(invoice["cost"]).to eq(((600000 - free_inference_tokens) * billing_rate).round(3))
  end

  it "handles inference quota and project credit together" do
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time + day, begin_time.to_date.to_time + 2 * day), 60000000)
    before = described_class.new(begin_time, end_time).run.first.content
    create_wildcard_discount(p1, 10)
    resource_credit = create_wildcard_credit(p1, 1)
    after = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    free_inference_tokens = FreeQuota.free_quotas["inference-tokens"]["value"]
    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    free_inference_tokens_credit = (free_inference_tokens * billing_rate).round(3)
    expect(before["free_inference_tokens_credit"]).to eq(free_inference_tokens_credit)
    expect(before["discount"]).to eq(0)
    expect(before["credit"]).to eq(free_inference_tokens_credit.round(3))
    expect(before["cost"]).to eq(((60000000 - free_inference_tokens) * billing_rate).round(3))
    expect(after["free_inference_tokens_credit"]).to eq(free_inference_tokens_credit)
    expect(after["discount"]).to eq((billing_rate * 60000000 * 0.1).round(3))
    expect(after["credit"]).to eq((1 + free_inference_tokens_credit).round(3))
    expect(after["cost"]).to eq((60000000 * billing_rate * 0.9 - free_inference_tokens_credit - 1).round(3))
    expect(resource_credit.reload.amount).to eq(0)
  end

  it "handles inference quota with two different models on the same day" do
    ie2 = InferenceEndpoint.create(name: "ie2", model_name: "test-model2", project_id: p1.id, is_public: true, visible: true, location_id: Location::HETZNER_FSN1_ID, vm_size: "size", replica_count: 1, boot_image: "image", storage_volumes: [], engine_params: "", engine: "vllm", private_subnet_id: ps.id, load_balancer_id: lb.id)
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 100000)
    generate_billing_record(p1, ie2, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 800000)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    free_inference_tokens = FreeQuota.free_quotas["inference-tokens"]["value"]
    billing_rate1 = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    billing_rate2 = BillingRate.from_resource_properties("InferenceTokens", ie2.model_name, "global")["unit_price"]
    expect(billing_rate1).to eq(0.0000000500)
    expect(billing_rate2).to eq(0.0000002000)
    expect(invoice["free_inference_tokens_credit"]).to eq((free_inference_tokens * billing_rate2).round(3))
    expect(invoice["cost"]).to eq((800000 - free_inference_tokens) * billing_rate2 + 100000 * billing_rate1)
    expect(invoice["resources"].count).to eq(2)
  end

  it "applies free inference tokens credit before an inference-scoped resource credit" do
    generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 1000000)

    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    inference_cost = (1000000 * billing_rate).round(3)
    free_credit = (FreeQuota.free_quotas["inference-tokens"]["value"] * billing_rate).round(3)
    resource_credit = ResourceCredit.create(project_id: p1.id, resource_type: "InferenceTokens", amount: inference_cost, active_from: Time.utc(2023, 5), name: "Inference Tokens Credit")

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    inference_line_item = invoice["resources"].find { it["line_items"].first["resource_type"] == "InferenceTokens" }["line_items"].first
    consumed = (inference_cost - free_credit).round(3)

    expect(invoice["free_inference_tokens_credit"]).to eq(free_credit)
    expect(invoice["credits"]).to eq([
      {"name" => "Free Inference Tokens", "amount" => free_credit},
      {"name" => "Inference Tokens Credit", "amount" => consumed},
    ])
    expect(invoice["credit"]).to eq(inference_cost)
    expect(inference_line_item["credits"]).to eq([
      {"name" => "Free Inference Tokens", "amount" => free_credit},
      {"name" => "Inference Tokens Credit", "amount" => consumed},
    ])
    expect(invoice["cost"]).to eq((invoice["subtotal"] - inference_cost).round(3))
    expect(resource_credit.reload.amount.to_f).to eq(free_credit)
  end

  it "applies free inference tokens credit before a wildcard resource credit" do
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 1000000)

    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    inference_cost = (1000000 * billing_rate).round(3)
    free_credit = (FreeQuota.free_quotas["inference-tokens"]["value"] * billing_rate).round(3)
    resource_credit = create_wildcard_credit(p1, 100)

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    consumed = (inference_cost - free_credit).round(3)

    expect(invoice["free_inference_tokens_credit"]).to eq(free_credit)
    expect(invoice["credits"]).to eq([
      {"name" => "Free Inference Tokens", "amount" => free_credit},
      {"name" => "Test Credit", "amount" => consumed},
    ])
    expect(invoice["cost"]).to eq(0)
    expect(resource_credit.reload.amount.to_f).to eq((100 - consumed).round(3))
  end

  it "does not consume a resource credit when free inference tokens credit covers all inference usage" do
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 100000)

    billing_rate = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    inference_cost = (100000 * billing_rate).round(3)
    resource_credit = ResourceCredit.create(project_id: p1.id, resource_type: "InferenceTokens", amount: 10, active_from: Time.utc(2023, 5), name: "Inference Tokens Credit")

    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content

    expect(invoice["free_inference_tokens_credit"]).to eq(inference_cost)
    expect(invoice["credits"]).to eq([{"name" => "Free Inference Tokens", "amount" => inference_cost}])
    expect(invoice["cost"]).to eq(0)
    expect(resource_credit.reload.amount.to_f).to eq(10)
  end

  context "with resource discounts" do
    let(:billing_rate) { BillingRate.from_resource_properties("VmVCpu", vm1.family, vm1.location.name, false, BILLING_RATE_ACTIVE_AT) }
    let(:gross_cost) { (vm1.vcpus * 672 * 60 * billing_rate["unit_price"]).round(3) }

    before do
      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    end

    it "applies a resource_type-scoped discount to the matching line item" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu",
        discount_percent: 20, active_from: Time.utc(2023, 5), name: "20% off VMs",
      )

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first
      expected_discount = (gross_cost * 0.2).round(3)

      expect(line_item["cost"]).to eq(gross_cost)
      expect(line_item["discount"]["name"]).to eq("20% off VMs")
      expect(line_item["discount"]["percent"]).to eq(20.0)
      expect(line_item["discount"]["amount"]).to eq(expected_discount)
      expect(invoice["resources"].first["cost"]).to eq(gross_cost)
      expect(invoice["subtotal"]).to eq(gross_cost)
      expect(invoice["discount"]).to eq(expected_discount)
      expect(invoice["discounts"]).to eq([{"name" => "20% off VMs", "amount" => expected_discount}])
      expect(invoice["cost"]).to eq((gross_cost - expected_discount).round(3))
    end

    it "does not apply when resource_family differs" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu", resource_family: "other-family",
        discount_percent: 20, active_from: Time.utc(2023, 5),
      )

      invoice = described_class.new(begin_time, end_time).run.first.content
      expect(invoice["resources"].first["line_items"].first).not_to have_key("discount")
      expect(invoice["subtotal"]).to eq(gross_cost)
    end

    it "does not apply when the discount is not yet active at the window start" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu",
        discount_percent: 20, active_from: Time.utc(2023, 8),
      )

      invoice = described_class.new(begin_time, end_time).run.first.content
      expect(invoice["resources"].first["line_items"].first).not_to have_key("discount")
    end

    it "does not apply when the discount has already ended at the window start" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu",
        discount_percent: 20,
        active_from: Time.utc(2023, 4), active_to: Time.utc(2023, 6),
      )

      invoice = described_class.new(begin_time, end_time).run.first.content
      expect(invoice["resources"].first["line_items"].first).not_to have_key("discount")
    end

    it "stacks a resource discount with a resource credit" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu",
        discount_percent: 20, active_from: Time.utc(2023, 5), name: "20% off VMs",
      )
      resource_credit = create_wildcard_credit(p1, 1)

      invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
      expected_discount = (gross_cost * 0.2).round(3)
      net_after_resource_discount = (gross_cost - expected_discount).round(3)
      expected_cost = (net_after_resource_discount - 1).round(3)

      expect(invoice["subtotal"]).to eq(gross_cost)
      expect(invoice["discount"]).to eq(expected_discount)
      expect(invoice["credit"]).to eq(1)
      expect(invoice["cost"]).to eq(expected_cost)
      expect(resource_credit.reload.amount).to eq(0)
    end

    it "applies a resource_id-scoped discount only to that resource" do
      vm2 = create_vm
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      ResourceDiscount.create(
        project_id: p1.id, resource_id: vm1.id, resource_type: "VmVCpu",
        discount_percent: 50, active_from: Time.utc(2023, 5),
      )

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[vm1.id]["line_items"].first["discount"]["percent"]).to eq(50.0)
      expect(resources[vm2.id]["line_items"].first).not_to have_key("discount")
    end
  end

  context "with resource credits attributed to line items" do
    let(:billing_rate) { BillingRate.from_resource_properties("VmVCpu", vm1.family, vm1.location.name, false, BILLING_RATE_ACTIVE_AT) }
    let(:gross_cost) { (vm1.vcpus * 672 * 60 * billing_rate["unit_price"]).round(3) }

    before do
      generate_billing_record(p1, vm1, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
    end

    it "attributes a wildcard credit fully to the only matching line item" do
      create_wildcard_credit(p1, 1, name: "Test Credit")
      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first
      expect(line_item["credits"]).to eq([{"name" => "Test Credit", "amount" => 1.0}])
    end

    it "does not attribute a credit that does not match any line item" do
      ResourceCredit.create(project_id: p1.id, resource_type: "InferenceTokens", amount: 10, active_from: Time.utc(2023, 5), name: "Unused Credit")
      invoice = described_class.new(begin_time, end_time).run.first.content
      expect(invoice["resources"].first["line_items"].first).not_to have_key("credits")
    end

    it "attributes credit based on the post-discount cost of the line item" do
      ResourceDiscount.create(
        project_id: p1.id, resource_type: "VmVCpu",
        discount_percent: 20, active_from: Time.utc(2023, 5), name: "20% off VMs",
      )
      net_after_discount = (gross_cost - (gross_cost * 0.2)).round(3)
      create_wildcard_credit(p1, net_after_discount, name: "Test Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([{"name" => "Test Credit", "amount" => net_after_discount}])
    end

    it "uses whatever remaining credit is available when processing line item" do
      vm2 = create_vm
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      create_wildcard_credit(p1, (gross_cost * 1.5).round(3), name: "Test Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      first, second = invoice["resources"].map { it["line_items"].first }

      expect(first["credits"]).to eq([{"name" => "Test Credit", "amount" => gross_cost}])
      expect(second["credits"]).to eq([{"name" => "Test Credit", "amount" => (gross_cost * 0.5).round(3)}])
    end

    it "does not exceed a line item's cost when multiple credits stack on it" do
      create_wildcard_credit(p1, gross_cost, name: "First Credit")
      create_wildcard_credit(p1, gross_cost, name: "Second Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([{"name" => "First Credit", "amount" => gross_cost}])
      expect(invoice["cost"]).to eq(0)
    end

    it "applies a more specific credit before a broader one, even when the broader one was created first" do
      ResourceCredit.create(project_id: p1.id, amount: gross_cost, active_from: Time.utc(2023, 5), name: "Wildcard Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", amount: gross_cost, active_from: Time.utc(2023, 5), name: "Standard VM Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([{"name" => "Standard VM Credit", "amount" => gross_cost}])
      expect(invoice["credit"]).to eq(gross_cost)
    end

    it "orders credits by broadness across more than two scopes, regardless of creation order" do
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), name: "Wildcard Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", amount: 1, active_from: Time.utc(2023, 5), name: "Type Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", resource_family: "standard", amount: 1, active_from: Time.utc(2023, 5), name: "Family Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 2))

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([
        {"name" => "Family Credit", "amount" => 1.0},
        {"name" => "Type Credit", "amount" => 1.0},
        {"name" => "Wildcard Credit", "amount" => 1.0},
      ])
    end

    it "prioritizes a credit expiring within the next 95 days" do
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), name: "No Expiry Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), active_to: Time.utc(2023, 8, 1), name: "Soon Expiry Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([
        {"name" => "Soon Expiry Credit", "amount" => 1.0},
        {"name" => "No Expiry Credit", "amount" => 1.0},
      ])
    end

    it "does not prioritize a credit expiring more than 95 days after the invoice end" do
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), name: "No Expiry Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), active_to: Time.utc(2023, 11, 1), name: "Distant Expiry Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([
        {"name" => "No Expiry Credit", "amount" => 1.0},
        {"name" => "Distant Expiry Credit", "amount" => 1.0},
      ])
    end

    it "prioritizes closer expiration over broadness for credits expiring in next 95 days" do
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", amount: 1, active_from: Time.utc(2023, 5), name: "Narrow Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, amount: 1, active_from: Time.utc(2023, 5), active_to: Time.utc(2023, 8, 1), name: "Soon Expiry Wildcard Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_item = invoice["resources"].first["line_items"].first

      expect(line_item["credits"]).to eq([
        {"name" => "Soon Expiry Wildcard Credit", "amount" => 1.0},
        {"name" => "Narrow Credit", "amount" => 1.0},
      ])
    end

    it "skips a line item already fully credited when a broader credit also covers an undrained one" do
      vm2 = create_vm(family: "burstable")
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      burstable_billing_rate = BillingRate.from_resource_properties("VmVCpu", "burstable", vm1.location.name, false, BILLING_RATE_ACTIVE_AT)
      burstable_cost = (vm2.vcpus * 672 * 60 * burstable_billing_rate["unit_price"]).round(3)

      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", resource_family: "standard", amount: gross_cost, active_from: Time.utc(2023, 5), name: "Standard VM Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, amount: gross_cost, active_from: Time.utc(2023, 5), name: "Wildcard Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[vm1.id]["line_items"].first["credits"]).to eq([{"name" => "Standard VM Credit", "amount" => gross_cost}])
      expect(resources[vm2.id]["line_items"].first["credits"]).to eq([{"name" => "Wildcard Credit", "amount" => burstable_cost}])
    end

    it "does not consume a credit not applicable to a line item, even if the invoice has remaining cost" do
      vm2 = create_vm(family: "burstable")
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))

      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", resource_family: "standard", amount: gross_cost, active_from: Time.utc(2023, 5), name: "First Standard VM Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 0))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", resource_family: "standard", amount: gross_cost, active_from: Time.utc(2023, 5), name: "Second Standard VM Credit", created_at: Time.utc(2023, 5, 1, 0, 0, 1))

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(invoice["credit"]).to eq(gross_cost)
      expect(invoice["credits"]).to eq([{"name" => "First Standard VM Credit", "amount" => gross_cost}])
      expect(resources[vm1.id]["line_items"].first["credits"]).to eq([{"name" => "First Standard VM Credit", "amount" => gross_cost}])
      expect(resources[vm2.id]["line_items"].first).not_to have_key("credits")
    end

    it "applies a resource_id-scoped credit only to that resource" do
      vm2 = create_vm
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      ResourceCredit.create(project_id: p1.id, resource_id: vm1.id, resource_type: "VmVCpu", amount: gross_cost, active_from: Time.utc(2023, 5), name: "VM1 Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[vm1.id]["line_items"].first["credits"]).to eq([{"name" => "VM1 Credit", "amount" => gross_cost}])
      expect(resources[vm2.id]["line_items"].first).not_to have_key("credits")
    end

    it "applies a resource_type-scoped credit only to that type" do
      storage_billing_rate_id = BillingRate.from_resource_properties("VmStorage", vm1.family, vm1.location.name, false, BILLING_RATE_ACTIVE_AT)["id"]
      BillingRecord.create(project_id: p1.id, resource_id: vm1.id, resource_name: vm1.name, span: Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day), billing_rate_id: storage_billing_rate_id, amount: 100)
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", amount: gross_cost, active_from: Time.utc(2023, 5), name: "VM Type Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      line_items = invoice["resources"].first["line_items"].to_h { [it["resource_type"], it] }

      expect(line_items["VmVCpu"]["credits"]).to eq([{"name" => "VM Type Credit", "amount" => gross_cost}])
      expect(line_items["VmStorage"]).not_to have_key("credits")
    end

    it "applies a resource_family-scoped credit only to that family" do
      vm2 = create_vm(family: "burstable")
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", resource_family: "standard", amount: gross_cost, active_from: Time.utc(2023, 5), name: "Standard Family Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[vm1.id]["line_items"].first["credits"]).to eq([{"name" => "Standard Family Credit", "amount" => gross_cost}])
      expect(resources[vm2.id]["line_items"].first).not_to have_key("credits")
    end

    it "applies a location-scoped credit only to that location" do
      vm2 = create_vm(location_id: Location::HETZNER_HEL1_ID)
      generate_billing_record(p1, vm2, Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day))
      ResourceCredit.create(project_id: p1.id, resource_type: "VmVCpu", location: "hetzner-fsn1", amount: gross_cost, active_from: Time.utc(2023, 5), name: "FSN1 Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[vm1.id]["line_items"].first["credits"]).to eq([{"name" => "FSN1 Credit", "amount" => gross_cost}])
      expect(resources[vm2.id]["line_items"].first).not_to have_key("credits")
    end

    it "applies a byoc-scoped credit only to byoc resources" do
      byoc_rate = BillingRate.from_resource_properties("PostgresVCpu", "standard-m8gd", "us-west-2", true, BILLING_RATE_ACTIVE_AT)
      byoc_resource_id = SecureRandom.uuid
      BillingRecord.create(project_id: p1.id, resource_id: byoc_resource_id, resource_name: "byoc-pg", span: Sequel::Postgres::PGRange.new(begin_time - 90 * day, end_time + 90 * day), billing_rate_id: byoc_rate["id"], amount: 2)
      byoc_cost = (2 * 672 * 60 * byoc_rate["unit_price"]).round(3)
      ResourceCredit.create(project_id: p1.id, byoc: true, amount: 1000, active_from: Time.utc(2023, 5), name: "BYOC Credit")

      invoice = described_class.new(begin_time, end_time).run.first.content
      resources = invoice["resources"].to_h { [it["resource_id"], it] }

      expect(resources[byoc_resource_id]["line_items"].first["credits"]).to eq([{"name" => "BYOC Credit", "amount" => byoc_cost}])
      expect(resources[vm1.id]["line_items"].first).not_to have_key("credits")
    end
  end

  it "handles inference quota with two different models on different days" do
    ie2 = InferenceEndpoint.create(name: "ie2", model_name: "test-model2", project_id: p1.id, is_public: true, visible: true, location_id: Location::HETZNER_FSN1_ID, vm_size: "size", replica_count: 1, boot_image: "image", storage_volumes: [], engine_params: "", engine: "vllm", private_subnet_id: ps.id, load_balancer_id: lb.id)
    generate_billing_record(p1, ie1, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time, begin_time.to_date.to_time + day), 100000)
    generate_billing_record(p1, ie2, Sequel::Postgres::PGRange.new(begin_time.to_date.to_time + 2 * day, begin_time.to_date.to_time + 3 * day), 800000)
    invoice = described_class.new(begin_time, end_time, save_result: true, eur_rate: 1.1).run.first.content
    free_inference_tokens = FreeQuota.free_quotas["inference-tokens"]["value"]
    billing_rate1 = BillingRate.from_resource_properties("InferenceTokens", ie1.model_name, "global")["unit_price"]
    billing_rate2 = BillingRate.from_resource_properties("InferenceTokens", ie2.model_name, "global")["unit_price"]
    expect(invoice["free_inference_tokens_credit"]).to eq(100000 * billing_rate1 + (free_inference_tokens - 100000) * billing_rate2)
    expect(invoice["cost"]).to eq((800000 - (free_inference_tokens - 100000)) * billing_rate2)
    expect(invoice["resources"].count).to eq(2)
  end
end

# rubocop:enable RSpec/NoExpectationExample

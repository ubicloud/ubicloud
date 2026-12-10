# frozen_string_literal: true

require_relative "../spec_helper"
require "stripe"

RSpec.describe Clover, "billing" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  before do
    login_api
    allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
  end

  it "returns 501 when billing is not enabled" do
    allow(Config).to receive(:stripe_secret_key).and_return(nil)

    get "/project/#{project.ubid}/billing/invoice"

    expect(last_response).to have_api_error(501, "Billing is not enabled. Set STRIPE_SECRET_KEY to enable billing.")
    expect(JSON.parse(last_response.body).dig("error", "type")).to eq("BillingNotEnabled")
  end

  it "returns 403 when user lacks billing permission" do
    project
    AccessControlEntry.dataset.destroy
    AccessControlEntry.create(project_id: project.id, subject_id: @pat.id, action_id: ActionType::NAME_MAP["Project:view"])

    get "/project/#{project.ubid}/billing/invoice"

    expect(last_response).to have_api_error(403, "Sorry, you don't have permission to continue with this request.")
  end

  it "lists finalized invoices of the project newest first" do
    get "/project/#{project.ubid}/billing/invoice"
    expect(JSON.parse(last_response.body)).to eq("items" => [])

    older = Invoice.create(
      project_id: project.id,
      invoice_number: "2305-#{project.id[-10..]}-0001",
      content: {"subtotal" => 10.0, "discount" => 1.0, "credit" => 0.5, "cost" => 8.5},
      begin_time: Time.utc(2023, 5),
      end_time: Time.utc(2023, 6),
      created_at: Time.utc(2023, 6, 1),
      status: "paid",
    )
    newer = Invoice.create(
      project_id: project.id,
      invoice_number: "2306-#{project.id[-10..]}-0001",
      content: {"subtotal" => 20.0, "discount" => 2.0, "credit" => 1.0, "cost" => 17.0},
      begin_time: Time.utc(2023, 6),
      end_time: Time.utc(2023, 7),
      created_at: Time.utc(2023, 7, 1),
      status: "unpaid",
    )
    other_project = user.create_project_with_default_policy("project-2")
    Invoice.create(
      project_id: other_project.id,
      invoice_number: "2307-#{other_project.id[-10..]}-0001",
      content: {"subtotal" => 30.0, "discount" => 0.0, "credit" => 0.0, "cost" => 30.0},
      begin_time: Time.utc(2023, 7),
      end_time: Time.utc(2023, 8),
      created_at: Time.utc(2023, 8, 1),
      status: "unpaid",
    )

    get "/project/#{project.ubid}/billing/invoice"

    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect(body).to eq("items" => [
      {
        "id" => newer.ubid,
        "invoice_number" => newer.invoice_number,
        "status" => "unpaid",
        "begin_time" => "2023-06-01T00:00:00Z",
        "end_time" => "2023-07-01T00:00:00Z",
        "subtotal" => 20.0,
        "discount" => 2.0,
        "credit" => 1.0,
        "tax" => 0,
        "total" => 17.0,
        "charge_currency" => "usd",
        "charge_amount_cents" => 1700,
      },
      {
        "id" => older.ubid,
        "invoice_number" => older.invoice_number,
        "status" => "paid",
        "begin_time" => "2023-05-01T00:00:00Z",
        "end_time" => "2023-06-01T00:00:00Z",
        "subtotal" => 10.0,
        "discount" => 1.0,
        "credit" => 0.5,
        "tax" => 0,
        "total" => 8.5,
        "charge_currency" => "usd",
        "charge_amount_cents" => 850,
      },
    ])
  end

  it "returns an invoice with its line items" do
    resource_id = Vm.generate_uuid
    invoice = Invoice.create(
      project_id: project.id,
      invoice_number: "2306-#{project.id[-10..]}-0002",
      content: {
        "subtotal" => 20.0,
        "discount" => 2.0,
        "credit" => 1.0,
        "cost" => 17.0,
        "vat_info" => {"rate" => 21, "reversed" => false, "amount" => 3.57},
        "usd_to_eur_rate" => 0.5,
        "resources" => [
          {
            "resource_id" => resource_id,
            "resource_name" => "vm-1",
            "line_items" => [
              {"location" => "hetzner-fsn1", "resource_type" => "VmVCpu", "resource_family" => "standard", "description" => "standard-2 Virtual Machine", "amount" => 2.0, "duration" => 18.5, "cost" => 15.0},
              {"location" => "hetzner-fsn1", "resource_type" => "VmStorage", "resource_family" => "standard", "description" => "20 GiB Storage for Virtual Machine", "amount" => 20.0, "duration" => 9.5, "cost" => 2.0},
            ],
          },
        ],
      },
      begin_time: Time.utc(2023, 6),
      end_time: Time.utc(2023, 7),
      created_at: Time.utc(2023, 7, 1),
      status: "paid",
    )

    get "/project/#{project.ubid}/billing/invoice/#{invoice.ubid}"

    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect(body).to eq(
      "id" => invoice.ubid,
      "invoice_number" => invoice.invoice_number,
      "status" => "paid",
      "begin_time" => "2023-06-01T00:00:00Z",
      "end_time" => "2023-07-01T00:00:00Z",
      "subtotal" => 20.0,
      "discount" => 2.0,
      "credit" => 1.0,
      "tax" => 3.57,
      "total" => 17.0,
      "charge_currency" => "eur",
      "charge_amount_cents" => 850,
      "items" => [
        {
          "resource_id" => UBID.to_ubid(resource_id),
          "resource_name" => "vm-1",
          "location" => "hetzner-fsn1",
          "resource_type" => "VmVCpu",
          "resource_family" => "standard",
          "description" => "standard-2 Virtual Machine",
          "amount" => 2.0,
          "duration" => 18,
          "cost" => 15.0,
        },
        {
          "resource_id" => UBID.to_ubid(resource_id),
          "resource_name" => "vm-1",
          "location" => "hetzner-fsn1",
          "resource_type" => "VmStorage",
          "resource_family" => "standard",
          "description" => "20 GiB Storage for Virtual Machine",
          "amount" => 20.0,
          "duration" => 9,
          "cost" => 2.0,
        },
      ],
    )
  end

  it "returns 404 for an invoice from another project" do
    other_project = user.create_project_with_default_policy("project-2")
    invoice = Invoice.create(
      project_id: other_project.id,
      invoice_number: "2306-#{other_project.id[-10..]}-0001",
      content: {"subtotal" => 10.0, "discount" => 0.0, "credit" => 0.0, "cost" => 10.0},
      begin_time: Time.utc(2023, 6),
      end_time: Time.utc(2023, 7),
      created_at: Time.utc(2023, 7, 1),
    )

    get "/project/#{project.ubid}/billing/invoice/#{invoice.ubid}"

    expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
  end

  it "returns the current invoice when there is no usage" do
    allow(Time).to receive(:now).and_return(Time.utc(2026, 11, 15))

    get "/project/#{project.ubid}/billing/invoice/current"

    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect(body).to eq(
      "status" => "current",
      "begin_time" => "2026-11-01T00:00:00Z",
      "end_time" => "2026-11-15T00:00:00Z",
      "subtotal" => 0.0,
      "discount" => 0.0,
      "credit" => 0.0,
      "tax" => 0,
      "total" => 0.0,
      "charge_currency" => "usd",
      "charge_amount_cents" => 0,
      "items" => [],
      "projected_total" => nil,
    )
  end

  it "returns the current invoice with usage and a projected total" do
    allow(Time).to receive(:now).and_return(Time.utc(2026, 11, 15))
    billing_info = BillingInfo.create(stripe_id: "cs_1234567890")
    project.update(billing_info_id: billing_info.id)
    vm = create_vm(project_id: project.id)
    br = BillingRecord.create(
      project_id: project.id,
      resource_id: vm.id,
      resource_name: vm.name,
      span: Sequel::Postgres::PGRange.new(Time.utc(2026, 11), nil),
      billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name, false, BILLING_RATE_ACTIVE_AT)["id"],
      amount: vm.vcpus,
    )
    customers_service = instance_double(Stripe::CustomerService)
    allow(StripeClient).to receive(:customers).and_return(customers_service)
    expect(customers_service).to receive(:retrieve).with("cs_1234567890").and_return({"name" => "John Doe", "address" => {"country" => "US"}, "metadata" => {}}).once

    get "/project/#{project.ubid}/billing/invoice/current"

    expect(last_response.status).to eq(200)
    unit_price = br.billing_rate["unit_price"]
    cost = (br.amount * 14 * 24 * 60 * unit_price).round(3)
    projected_total = (br.amount * 672 * 60 * unit_price).round(3)
    expect(JSON.parse(last_response.body)).to eq(
      "status" => "current",
      "begin_time" => "2026-11-01T00:00:00Z",
      "end_time" => "2026-11-15T00:00:00Z",
      "subtotal" => cost,
      "discount" => 0,
      "credit" => 0,
      "tax" => 0,
      "total" => cost,
      "charge_currency" => "usd",
      "charge_amount_cents" => (cost.round(2) * 100).round,
      "items" => [
        {
          "resource_id" => vm.ubid,
          "resource_name" => vm.name,
          "location" => br.billing_rate["location"],
          "resource_type" => "VmVCpu",
          "resource_family" => br.billing_rate["resource_family"],
          "description" => "standard-2 Virtual Machine",
          "amount" => 2.0,
          "duration" => 20160,
          "cost" => cost,
        },
      ],
      "projected_total" => projected_total,
    )
  end
end

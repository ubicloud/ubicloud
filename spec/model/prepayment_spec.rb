# frozen_string_literal: true

require "stripe"
require_relative "spec_helper"

RSpec.describe Prepayment do
  let(:billing_info) { BillingInfo.create(stripe_id: "cs_1234567890") }
  let(:project) { Project.create(name: "test", billing_info_id: billing_info.id) }
  let(:payment_intents_service) { instance_double(Stripe::PaymentIntentService) }

  before do
    allow(StripeClient).to receive(:payment_intents).and_return(payment_intents_service)
  end

  it "keeps the initial amount when the remaining amount changes" do
    prepayment = described_class.create(project_id: project.id, name: "Prepaid", amount: 5, stripe_payment_intent_id: "pi_1234567890")
    prepayment.update(amount: 2)
    expect(prepayment.reload.initial_amount).to eq(5)
    expect(prepayment.amount).to eq(2)
    expect(project.prepayments).to eq([prepayment])
  end

  describe ".charge" do
    it "charges the first payment method that works and records the prepayment" do
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", created_at: Time.now + 10)
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2", created_at: Time.now)
      expect(payment_intents_service).to receive(:create).with(hash_including(payment_method: "pm_1")).and_raise(Stripe::CardError.new("Declined", {}))
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with({
        amount: 600,
        currency: "usd",
        confirm: true,
        off_session: true,
        customer: "cs_1234567890",
        payment_method: "pm_2",
        description: "Prepaid cache storage for test/repo",
        metadata: {project: project.ubid},
      }).and_return(double(Stripe::PaymentIntent, status: "succeeded", id: "pi_1234567890"))
      # rubocop:enable RSpec/VerifiedDoubles

      prepayment = described_class.charge(project, amount: 6.0, name: "Prepaid cache storage for test/repo")
      expect(prepayment.reload.initial_amount).to eq(6)
      expect(prepayment.amount).to eq(6)
      expect(prepayment.stripe_payment_intent_id).to eq("pi_1234567890")
      expect(project.reload.reputation).to eq("verified")
    end

    it "fails if no payment method works" do
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", created_at: Time.now + 10)
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_2", created_at: Time.now)
      expect(payment_intents_service).to receive(:create).with(hash_including(payment_method: "pm_1")).and_raise(Stripe::CardError.new("Declined.", {}))
      # rubocop:disable RSpec/VerifiedDoubles
      expect(payment_intents_service).to receive(:create).with(hash_including(payment_method: "pm_2")).and_return(double(Stripe::PaymentIntent, status: "requires_action", id: "pi_1234567890"))
      # rubocop:enable RSpec/VerifiedDoubles

      expect { described_class.charge(project, amount: 1.0, name: "Prepaid") }.to raise_error(CloverError, "We could not charge your card: Declined. Payment pi_1234567890 has status requires_action")
      expect(described_class.count).to eq(0)
    end

    it "fails if the project has no payment method" do
      expect { described_class.charge(project, amount: 1.0, name: "Prepaid") }.to raise_error(CloverError, "We could not charge your card: no payment method")
    end
  end
end

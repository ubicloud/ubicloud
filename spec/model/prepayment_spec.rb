# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prepayment do
  let(:project) { Project.create(name: "test") }

  it "keeps the initial amount when the remaining amount changes" do
    prepayment = described_class.create(project_id: project.id, name: "Prepaid", amount: 5, stripe_payment_intent_id: "pi_1234567890")
    prepayment.update(amount: 2)
    expect(prepayment.reload.initial_amount).to eq(5)
    expect(prepayment.amount).to eq(2)
    expect(project.prepayments).to eq([prepayment])
  end
end

# frozen_string_literal: true

require_relative "../model"

class Prepayment < Sequel::Model
  many_to_one :project, read_only: true

  plugin ResourceMethods

  dataset_module do
    where :remaining, Sequel[:amount] > 0
  end

  def self.charge(project, amount:, name:)
    billing_info = project.billing_info
    errors = []
    billing_info.payment_methods.each do |pm|
      payment_intent = StripeClient.payment_intents.create({
        amount: (amount * 100).round,
        currency: "usd",
        confirm: true,
        off_session: true,
        customer: billing_info.stripe_id,
        payment_method: pm.stripe_id,
        description: name,
        metadata: {project: project.ubid},
      })
    rescue Stripe::CardError => e
      errors << e.message
    else
      unless payment_intent.status == "succeeded"
        errors << "Payment #{payment_intent.id} has status #{payment_intent.status}"
        next
      end

      Clog.emit("Prepayment charged", {prepayment_charged: {project: project.ubid, payment_method: pm.ubid, amount:, intent_id: payment_intent.id}})
      project.verify_by_payment(amount)
      return create(project_id: project.id, name:, amount:, stripe_payment_intent_id: payment_intent.id)
    end

    Clog.emit("Prepayment not charged", {prepayment_not_charged: {project: project.ubid, amount:, errors:}})
    fail CloverError.new(400, "PaymentFailed", "We could not charge your card: #{errors.empty? ? "no payment method" : errors.join(" ")}")
  end

  def before_validation
    self.initial_amount = amount if new?
    super
  end
end

# Table: prepayment
# Columns:
#  id                       | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(726)
#  created_at               | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  project_id               | uuid                     | NOT NULL
#  name                     | text                     | NOT NULL
#  initial_amount           | numeric                  | NOT NULL
#  amount                   | numeric                  | NOT NULL
#  stripe_payment_intent_id | text                     | NOT NULL
# Indexes:
#  prepayment_pkey                         | PRIMARY KEY btree (id)
#  prepayment_stripe_payment_intent_id_key | UNIQUE btree (stripe_payment_intent_id)
#  prepayment_project_id_index             | btree (project_id)
# Check constraints:
#  prepayment_amount_range         | (amount >= 0::numeric)
#  prepayment_initial_amount_range | (initial_amount > 0::numeric)
# Foreign key constraints:
#  prepayment_project_id_fkey | (project_id) REFERENCES project(id)

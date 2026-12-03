# frozen_string_literal: true

require "countries"

class Clover
  hash_branch(:project_prefix, "billing") do |r|
    unless Config.stripe_secret_key
      message = "Billing is not enabled. Set STRIPE_SECRET_KEY to enable billing."
      if api?
        no_authorization_needed
        raise CloverError.new(501, "BillingNotEnabled", message)
      end
      response.status = 501
      response.content_type = :text
      next message
    end

    authorize("Project:billing", @project)

    r.on "invoice" do
      r.get api? do
        {items: Serializers::InvoiceApi.serialize(@project.invoices)}
      end

      r.on ["current", :ubid_uuid] do |id|
        if id == "current"
          billing_info = @project.billing_info
          invoice = @project.current_invoice(billing_info:)
        else
          next unless (invoice = @project.invoices_dataset.with_pk(id))
        end

        r.get true do
          if invoice.status == "current"
            projected = @project.projected_invoice(now: invoice.end_time, billing_info:)
            if projected.begin_time == invoice.begin_time
              @projected_invoice = projected if projected.cost > invoice.cost
              @usage_chart = BillingUsage.new(@project, projected.begin_time, projected.end_time, now: invoice.end_time).series if web?
            end
            if api?
              Serializers::InvoiceApi.serialize(invoice, detailed: true).merge!(projected_total: @projected_invoice&.cost)
            else
              @invoice_data = invoice.serialized
              view "project/invoice"
            end
          elsif api?
            Serializers::InvoiceApi.serialize(invoice, detailed: true)
          else
            response.attachment invoice.filename, "inline"
            begin
              Invoice.blob_storage_client.get_object(bucket: Config.invoices_bucket_name, key: invoice.blob_key).body.read
            rescue Aws::S3::Errors::NoSuchKey
              Clog.emit("Could not find the invoice", {not_found_invoice: {invoice_ubid: invoice.ubid}})
              invoice.generate_pdf
            end
          end
        end

        r.post web?, "pay" do
          no_audit_log
          handle_validation_failure("project/billing")
          raise_web_error("Invoice is not payable") unless invoice.payable?
          bi = invoice.project.billing_info
          checkout = StripeClient.checkout.sessions.create(
            payment_method_types: ["card"],
            mode: "payment",
            line_items: [{
              price_data: {
                currency: invoice.charge_currency,
                product_data: {
                  name: "Invoice Payment",
                  description: invoice.invoice_number,
                },
                unit_amount: invoice.charge_amount_cents,
              },
              quantity: 1,
            }],
            payment_intent_data: {
              capture_method: "automatic",
            },
            customer: bi.stripe_id,
            metadata: {
              invoice: invoice.ubid,
            },
            billing_address_collection: "auto",
            success_url: "#{Config.base_url}#{path(invoice)}/success?session_id={CHECKOUT_SESSION_ID}",
            cancel_url: "#{Config.base_url}#{billing_path}",
          )

          r.redirect checkout.url, 303
        end

        r.get web?, "success" do
          handle_validation_failure("project/billing")
          session_id = typecast_params.str!("session_id")
          begin
            checkout_session = StripeClient.checkout.sessions.retrieve(session_id, {expand: ["payment_intent"]})
          rescue Stripe::InvalidRequestError => e
            Clog.emit("invalid invoice payment", {unsuccessful_invoice_payment: {invoice_ubid: invoice.ubid, session_id:, message: e.message}})
            raise_web_error("We couldn't validate your payment. If you think this is a mistake, please reach out to our support team at support@ubicloud")
          end
          unless checkout_session["customer"] == @project.billing_info.stripe_id && checkout_session["metadata"]["invoice"] == invoice.ubid && checkout_session["payment_status"] == "paid"
            Clog.emit("unsuccessful invoice payment", {unsuccessful_invoice_payment: {invoice_ubid: invoice.ubid, session_id:}})
            raise_web_error("Invoice payment was not successful")
          end
          payment_intent = checkout_session["payment_intent"]
          newly_paid = DB.transaction do
            invoice.lock!
            next false if invoice.status == "paid"
            invoice.update(status: "paid", content: invoice.content.merge(
              "payment_intent" => payment_intent["id"],
              "paid_at" => Time.at(payment_intent["created"]).utc,
            ))
          end
          if newly_paid
            @project.verify_by_payment(invoice.cost.to_f)
            invoice.send_success_email
          end
          flash["notice"] = "Invoice #{invoice.invoice_number} paid successfully"

          r.redirect billing_path
        end
      end
    end

    r.web do
      r.get true do
        view "project/billing"
      end

      r.post true do
        if @project.billing_info
          handle_validation_failure("project/billing")
          tp = typecast_params
          begin
            BillingInfo.update_or_create_stripe_customer(@project,
              **tp.convert!(symbolize: true) do |tp|
                tp.nonempty_str!(%w[name email country address])
                tp.nonempty_str(%w[state city postal_code])
                tp.str!("tax_id")
                tp.str(%w[company_name note])
              end)
            audit_log(@project, "update_billing")
          rescue Stripe::InvalidRequestError => e
            raise_web_error(e.message)
          end

          flash["notice"] = "Billing info updated"
          r.redirect billing_path
        else
          no_audit_log
        end

        checkout = StripeClient.checkout.sessions.create(
          payment_method_types: ["card"],
          mode: "setup",
          customer_creation: "always",
          billing_address_collection: "required",
          success_url: "#{Config.base_url}#{@project.path}/billing/success?session_id={CHECKOUT_SESSION_ID}",
          cancel_url: "#{Config.base_url}#{@project.path}/billing",
        )

        r.redirect checkout.url, 303
      end

      r.get "success" do
        handle_validation_failure("project/billing")
        session_id = typecast_params.nonempty_str!("session_id")
        begin
          checkout_session = StripeClient.checkout.sessions.retrieve(session_id)
        rescue Stripe::InvalidRequestError
          raise_web_error("We couldn't add your payment method. Please try again or contact our support team at support@ubicloud.com.")
        end
        setup_intent = StripeClient.setup_intents.retrieve(checkout_session["setup_intent"])

        unless (stripe_id = setup_intent["payment_method"])
          raise_web_error("We couldn't add your payment method. Please try again or contact our support team at support@ubicloud.com.")
        end

        stripe_payment_method = StripeClient.payment_methods.retrieve(stripe_id)
        card_fingerprint = stripe_payment_method["card"]["fingerprint"]
        if PaymentMethod.fraud?(card_fingerprint)
          raise_web_error("Payment method you added is labeled as fraud. Please contact support.")
        end

        # Pre-authorize card to check if it is valid, if so
        # authorization won't be captured and will be refunded immediately
        begin
          customer_stripe_id = setup_intent["customer"]

          # Pre-authorizing random amount to verify card. As it is
          # commonly done with other companies, apparently it is
          # better to detect fraud then pre-authorizing fixed amount.
          # That money will be kept until next billing period and if
          # it's not a fraud, it will be applied to the invoice.
          if (payment_intent_id = typecast_params.nonempty_str("payment_intent"))
            payment_intent = StripeClient.payment_intents.retrieve(payment_intent_id)
          else
            preauth_params = {
              amount: [100, 200, 300, 400, 500].sample,
              currency: "usd",
              confirm: true,
              capture_method: "manual",
              customer: customer_stripe_id,
              payment_method: stripe_id,
            }
            # RBI rules make Indian issuers decline foreign charges that skip 3D Secure.
            if stripe_payment_method["card"]["country"] == "IN"
              preauth_params[:payment_method_options] = {card: {request_three_d_secure: "any"}}
              preauth_params[:return_url] = "#{Config.base_url}#{@project.path}/billing/success?session_id=#{session_id}"
            else
              preauth_params[:off_session] = true
            end
            payment_intent = StripeClient.payment_intents.create(preauth_params)
          end
        rescue Stripe::StripeError => e
          failure = {error_class: e.class.name, code: e.code, decline_code: e.error&.decline_code, message: e.message, payment_intent_id: e.error&.payment_intent&.id}
        else
          if payment_intent_id && (payment_intent.customer != customer_stripe_id || payment_intent.payment_method != stripe_id)
            failure = {payment_intent_mismatch: true, payment_intent_id: payment_intent.id}
          elsif payment_intent.status == "requires_action"
            three_d_secure_url = payment_intent.next_action.redirect_to_url.url
          elsif payment_intent.status != "requires_capture"
            failure = {payment_intent_status: payment_intent.status, payment_intent_id: payment_intent.id}
          end
        end

        if failure
          Clog.emit("Couldn't pre-authorize card", {card_authorization: {project_id: @project.id, customer_stripe_id:, **failure}})
          raise_web_error("We couldn't pre-authorize your card for verification. Please make sure it can be pre-authorized up to $5 or contact our support team at support@ubicloud.com.")
        end

        r.redirect three_d_secure_url if three_d_secure_url

        preauth_amount = payment_intent.amount
        DB.transaction do
          unless (billing_info = @project.billing_info)
            billing_info = BillingInfo.create(stripe_id: customer_stripe_id)
            @project.update(billing_info_id: billing_info.id)
          end

          PaymentMethod.create(billing_info_id: billing_info.id, stripe_id:, card_fingerprint:, preauth_intent_id: payment_intent.id, preauth_amount:)
        end

        unless @project.billing_info.has_address?
          StripeClient.customers.update(@project.billing_info.stripe_id, {
            address: stripe_payment_method["billing_details"]["address"].to_hash,
          })
        end

        flash["notice"] = "Payment method added successfully. $#{preauth_amount / 100} is authorized on your card for verification purposes. It's canceled already and depending on your bank, it may take up to two weeks to refund the money."
        r.redirect(session.delete("github_actions_setup_path") || billing_path)
      end

      r.on "payment-method" do
        r.get "create" do
          next unless (billing_info = @project.billing_info)

          checkout = StripeClient.checkout.sessions.create(
            payment_method_types: ["card"],
            mode: "setup",
            customer: billing_info.stripe_id,
            billing_address_collection: billing_info.has_address? ? "auto" : "required",
            success_url: "#{Config.base_url}#{@project.path}/billing/success?session_id={CHECKOUT_SESSION_ID}",
            cancel_url: "#{Config.base_url}#{@project.path}/billing",
          )

          r.redirect checkout.url, 303
        end

        r.delete :ubid_uuid do |id|
          next unless (payment_method = @project.payment_methods_dataset.with_pk(id))

          unless payment_method.billing_info.payment_methods_dataset.count > 1
            flash["error"] = "You can't delete the last payment method of a project."
            r.redirect @project, "/billing"
          end

          payment_method.detach_stripe
          DB.transaction do
            payment_method.destroy
            audit_log(payment_method, "destroy")
          end

          flash["notice"] = "Payment method deleted"
          r.redirect @project, "/billing"
        end
      end
    end
  end
end

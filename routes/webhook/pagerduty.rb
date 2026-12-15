# frozen_string_literal: true

class Clover
  hash_branch(:webhook_prefix, "pagerduty") do |r|
    r.post true do
      next unless (secret = Config.pagerduty_webhook_secret)

      body = r.body.read
      next 401 unless (signatures = r.headers["x-pagerduty-signature"])
      expected_signature = "v1=#{OpenSSL::HMAC.hexdigest("SHA256", secret, body)}"
      next 401 unless signatures.split(",").any? { Rack::Utils.secure_compare(it, expected_signature) }

      Page.record_pagerduty_event(JSON.parse(body)["event"])

      204
    end
  end
end

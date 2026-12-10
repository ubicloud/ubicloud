# frozen_string_literal: true

class UbiCli
  on("bi", "set-cutoff") do
    desc "Set the spending cutoff"

    banner "ubi bi set-cutoff limit"

    help_example "ubi bi set-cutoff 500    # No new resources once this month's usage exceeds $500"

    args 1

    run do |limit, _, cmd|
      limit = sdk.usage_alert.set_cutoff(need_integer_arg(limit, "limit", cmd))[:limit]
      response("Spending cutoff set to $#{limit}")
    end
  end
end

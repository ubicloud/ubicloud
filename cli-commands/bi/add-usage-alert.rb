# frozen_string_literal: true

class UbiCli
  on("bi", "add-usage-alert") do
    desc "Add a usage alert"

    banner "ubi bi add-usage-alert name limit"

    help_example "ubi bi add-usage-alert my-alert 100    # Email when this month's usage exceeds $100"

    args 2

    run do |name, limit, _, cmd|
      id = sdk.usage_alert.create(name:, limit: need_integer_arg(limit, "limit", cmd)).id
      response("Usage alert created with id: #{id}")
    end
  end
end

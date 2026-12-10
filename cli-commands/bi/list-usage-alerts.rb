# frozen_string_literal: true

class UbiCli
  on("bi", "list-usage-alerts") do
    desc "List usage alerts"

    key = :bi_list_usage_alerts

    options("ubi bi list-usage-alerts [options]", key:) do
      on("-N", "--no-headers", "do not show headers")
    end

    run do |opts|
      opts = opts[key]
      items = sdk.usage_alert.list
      response(format_rows(%i[id name limit email], items, headers: opts[:"no-headers"] != false))
    end
  end
end

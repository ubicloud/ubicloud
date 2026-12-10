# frozen_string_literal: true

class UbiCli
  on("bi", "show-cutoff") do
    desc "Show the spending cutoff"

    banner "ubi bi show-cutoff"

    run do
      cutoff = sdk.usage_alert.cutoff
      response(["limit: ", cutoff[:limit].to_s, "\n", "cutoff-at: ", cutoff[:cutoff_at].to_s, "\n"])
    end
  end
end

# frozen_string_literal: true

class UbiCli
  on("bi", "remove-cutoff") do
    desc "Remove the spending cutoff"

    banner "ubi bi remove-cutoff"

    run do
      sdk.usage_alert.remove_cutoff
      response("Spending cutoff, if it existed, has been removed")
    end
  end
end

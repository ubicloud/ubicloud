# frozen_string_literal: true

class UbiCli
  on("bi", "delete-usage-alert") do
    desc "Delete a usage alert"

    banner "ubi bi delete-usage-alert usage-alert-id"

    args 1

    run do |id, _, cmd|
      raise Rodish::CommandFailure.new("invalid usage alert id format", cmd) unless /\A(?:et|va)[a-tv-z0-9]{24}\z/.match?(id)
      sdk.usage_alert.new(id:).destroy
      response("Usage alert, if it existed, has been deleted")
    end
  end
end

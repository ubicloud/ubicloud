# frozen_string_literal: true

class UbiCli
  on("bi") do
    desc "Manage billing"

    banner "ubi bi command [...]"

    # simplecov:disable
    unless Config.production? || ENV["FORCE_AUTOLOAD"] == "1"
      autoload_subcommand_dir("cli-commands/bi")
    end
    # simplecov:enable
  end
end

Unreloader.record_dependency(__FILE__, "cli-commands/bi")

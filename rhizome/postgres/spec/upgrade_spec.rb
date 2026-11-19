# frozen_string_literal: true

require_relative "../../common/spec/shell_script_helper"

RSpec.describe "upgrade" do
  include ShellScriptHelper

  it "fails with wrong number of arguments" do
    [[], %w[18 16 extra]].each do |args|
      result = run_script("postgres/bin/upgrade", *args, stubs: {"sudo" => ""})
      expect(result.status).to eq 1
      expect(result.err).to include "Wrong number of arguments. Expected 1 or 2, Given #{args.size}"
      expect(result.calls).to eq ""
    end
  end
end

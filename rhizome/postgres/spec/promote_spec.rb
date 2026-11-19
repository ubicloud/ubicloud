# frozen_string_literal: true

require_relative "../../common/spec/shell_script_helper"

RSpec.describe "promote" do
  include ShellScriptHelper

  it "fails with wrong number of arguments" do
    result = run_script("postgres/bin/promote", stubs: {"sudo" => ""})
    expect(result.status).to eq 1
    expect(result.err).to include "Wrong number of arguments. Expected 1, Given 0"
    expect(result.calls).to eq ""
  end

  it "promotes a server in recovery" do
    result = run_script("postgres/bin/promote", "16", stubs: {"sudo" => "echo t"})
    expect(result.status).to eq 0
    expect(result.calls).to eq "sudo -u postgres psql -t -c SELECT pg_catalog.pg_is_in_recovery();\nsudo -u postgres psql -t -c SELECT pg_promote(true, 300)\n"
  end

  it "skips a server that is already promoted" do
    result = run_script("postgres/bin/promote", "16", stubs: {"sudo" => "echo f"})
    expect(result.status).to eq 0
    expect(result.out).to include "Server is already promoted (not in recovery mode)"
    expect(result.calls).to eq "sudo -u postgres psql -t -c SELECT pg_catalog.pg_is_in_recovery();\n"
  end
end

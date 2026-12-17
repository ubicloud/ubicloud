# frozen_string_literal: true

require "open3"
require "tmpdir"

module ShellScriptHelper
  Result = Struct.new(:out, :err, :status, :calls)

  # Each stub logs its name and arguments to calls, then runs its body
  def run_script(path, *args, stubs: {}.freeze)
    script = File.expand_path("../../#{path}", __dir__)
    Dir.mktmpdir do |bin|
      calls = File.join(bin, "calls")
      File.write(calls, "")
      stubs.each do |name, body|
        File.write(File.join(bin, name), "#!/bin/sh\necho \"#{name} $*\" >> #{calls}\n#{body}\n", perm: 0o755)
      end

      out, err, status = Open3.capture3({"PATH" => "#{bin}:#{ENV["PATH"]}"}, script, *args)
      Result.new(out, err, status.exitstatus, File.read(calls))
    end
  end
end

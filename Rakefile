# frozen_string_literal: true

use_auto_parallel_tests = nil
auto_parallel_tests_file = ".auto-parallel-tests"

auto_parallel_tests = lambda do
  if use_auto_parallel_tests.nil?
    use_auto_parallel_tests = File.file?(auto_parallel_tests_file) && File.binread(auto_parallel_tests_file) == "1"
  end

  use_auto_parallel_tests
end

ncpu = nil
nproc = lambda do
  return ncpu if ncpu

  require "etc"
  # Limit to 10 processes, as higher number results in more time
  ncpu = Etc.nprocessors.clamp(1, 10).to_s
end

task_runner = lambda do |env, *args|
  env = env.is_a?(String) ? {"RACK_ENV" => env} : env
  sh(env, FileUtils::RUBY, "bin/rake-task-runner", *args)
end

desc "Migrate test database to latest version"
task test_up: [:_test_up, :refresh_sequel_caches, :annotate]

desc "Migrate test database down. Must specify VERSION environment variable."
task test_down: [:_test_down, :refresh_sequel_caches, :annotate]

# rubocop:disable Rake/Desc
task :_test_up do
  task_runner.call("test", "migrate", "", nproc.call)
end

migrate_version = lambda do
  # Update .github/workflows/ci.yml when updating this
  last_irreversible_migration = 20250721
  version = ENV["VERSION"]
  unless version && File.file?(version)
    version = version.to_i
    unless version >= last_irreversible_migration
      raise "Must provide VERSION environment variable >= #{last_irreversible_migration} (or a migration filename) to migrate down"
    end
  end
  version.to_s
end

task :_test_down do
  task_runner.call("test", "migrate", migrate_version.call, nproc.call)
end
# rubocop:enable Rake/Desc

desc "Migrate development database to latest version"
task :dev_up do
  task_runner.call("development", "migrate", "", "0")
end

desc "Migrate development database down. Must specify VERSION environment variable."
task :dev_down do
  task_runner.call("development", "migrate", migrate_version.call, "0")
end

desc "Migrate production database to latest version"
task :prod_up do
  task_runner.call("production", "migrate", "", "0")
end

desc "Refresh Sequel caches"
task :refresh_sequel_caches do
  task_runner.call({"RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1"}, "refresh_sequel_caches")
end

desc "Dump Sequel caches to text, useful for diffing"
task :dump_sequel_caches do
  task_runner.call("test", "dump_sequel_caches")
end

# Database setup

desc "Setup database"
task :setup_database, [:env, :parallel] do |_, args|
  env = args[:env]
  raise "env must be test or development" unless ["test", "development"].include?(env)

  parallel = args[:parallel] && args[:parallel] != "false"
  raise "parallel can only be used in test" if parallel && env != "test"

  File.binwrite(auto_parallel_tests_file, "1") if parallel && !File.file?(auto_parallel_tests_file)

  database_name = "clover_#{env}"
  sh "dropdb --if-exists -U postgres #{database_name}"
  sh "createdb -U postgres -O clover #{database_name}"
  sh "psql -U postgres -c 'CREATE EXTENSION citext; CREATE EXTENSION btree_gist;' #{database_name}"

  task_runner.call(env, "migrate", "", (env == "test") ? nproc.call : "0")
end

desc "Generate a new .env.rb"
task :overwrite_envrb do
  require "securerandom"

  File.write(".env.rb", <<ENVRB)
# frozen_string_literal: true

case ENV["RACK_ENV"] ||= "development"
when "test"
  ENV["CLOVER_SESSION_SECRET"] ||= "#{SecureRandom.base64(64)}"
  ENV["CLOVER_DATABASE_URL"] ||= "postgres:///clover_test\#{ENV["TEST_ENV_NUMBER"]}?user=clover"
  ENV["CLOVER_COLUMN_ENCRYPTION_KEY"] ||= "#{SecureRandom.base64(32)}"
  ENV["CLOVER_RUNTIME_TOKEN_SECRET"] ||= "#{SecureRandom.base64(64)}"
else
  ENV["CLOVER_SESSION_SECRET"] ||= "#{SecureRandom.base64(64)}"
  ENV["CLOVER_DATABASE_URL"] ||= "postgres:///clover_development?user=clover"
  ENV["CLOVER_COLUMN_ENCRYPTION_KEY"] ||= "#{SecureRandom.base64(32)}"
  ENV["CLOVER_RUNTIME_TOKEN_SECRET"] ||= "#{SecureRandom.base64(64)}"
end
ENVRB
end

# Specs

desc "Run specs in with coverage in unfrozen mode, and without coverage in frozen mode"
task default: :coverage

rspec = lambda do |env|
  sh(env.merge("RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1"), "bundle", "exec", "rspec", "spec")
end

turbo_tests = lambda do |env|
  sh(env.merge("RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1"), "bundle", "exec", "turbo_tests", "-n", nproc.call)
end

spec = lambda do |env|
  (auto_parallel_tests.call ? turbo_tests : rspec).call(env)
end

desc "Run specs with coverage"
task "coverage" => [:coverage_spec]

{
  "sspec" => [" in serial", rspec],
  "pspec" => [" in parallel", turbo_tests],
  "spec" => ["", spec],
}.each do |task_suffix, (desc_suffix, block)|
  desc "Run specs#{desc_suffix}"
  task task_suffix do
    block.call({})
  end

  desc "Run specs#{desc_suffix} with frozen core, Database, and models (similar to production)"
  task "frozen_#{task_suffix}" do
    block.call("CLOVER_FREEZE" => "true")
  end
end

coverage_setup = lambda do
  FileUtils.rm_rf("coverage/views")
  FileUtils.mkdir_p("coverage/views/admin")
  # Leftover results from a previous run satisfy the reporting worker's
  # PARALLEL_TEST_GROUPS count, making it report before the other workers
  # of the current run finish.
  FileUtils.rm_f("coverage/.resultset.json")
end

desc "Run specs with coverage"
task "coverage_spec" do
  Rake::Task[auto_parallel_tests.call ? "coverage_pspec" : "coverage_sspec"].invoke
end

desc "Run specs in serial with coverage"
task "coverage_sspec" do
  coverage_setup.call
  rspec.call("COVERAGE" => "1", "RODA_RENDER_COMPILED_METHOD_SUPPORT" => "no")
end

desc "Run specs in parallel with coverage"
task "coverage_pspec" do
  output_file = "coverage/output.txt"
  coverage_setup.call
  command = "bash -o pipefail -c 'bundle exec turbo_tests -n #{nproc.call} 2>&1 | tee #{output_file}'"
  sh({"RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1", "COVERAGE" => "1", "RODA_RENDER_COMPILED_METHOD_SUPPORT" => "no", "PARALLEL_TEST_GROUPS" => nproc.call}, command)
  command_output = File.binread(output_file)
  coverages = %w[Line Branch].map! do |type|
    if (match = command_output.match(/#{type} coverage: (\d+) \/ (\d+) \(100\.00%\)/))
      match[1] == match[2]
    end
  end
  unless coverages.all?
    warn "SimpleCov failed with exit 2 due to a coverage related error"
    exit(2)
  end
  exit(1) if command_output.include?("\nFailures:\n")
ensure
  File.delete(output_file) if File.file?(output_file)
end

desc "Run api tests in parallel"
task "api_spec" do
  sh({"RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1"}, "bundle", "exec", "turbo_tests", "-n", nproc.call, "spec/routes/api")
end

desc "Run web tests in parallel"
task "web_spec" do
  sh({"RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1"}, "bundle", "exec", "turbo_tests", "-n", nproc.call, *Dir["spec/routes/web/{*_spec.rb,webhook,project}"])
end

desc "Run route specs checking no SSH access from web process"
task "route_spec" do
  sh({"RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1", "PROCESS_TYPE" => "web", "CHECK_HTTP_REQUEST_INSIDE_TRANSACTION" => "1"}, "bundle", "exec", "turbo_tests", "-n", nproc.call, "spec/routes")
end

desc "Run admin site OIDC login tests, with the feature enabled"
task "admin_oidc_spec" do
  sh({"RUBYOPT" => "-w", "RACK_ENV" => "test", "FORCE_AUTOLOAD" => "1", "ADMIN_URL" => "http://admin.ubicloud.com", "CLOVER_ADMIN_OIDC_PROVIDER_ID" => "54b7c03d-b5c8-8016-83ef-13573fa9c51f", "CLOVER_ADMIN_OIDC_GROUPS" => "admins", "CLOVER_ADMIN_OIDC_VIEWER_GROUPS" => "viewers"}, "bundle", "exec", "rspec", "spec/routes/web/admin/oidc_auth_test.rb")
end

desc "Run rhizome (data plane) tests"
task "rhizome_spec" do
  sh "COVERAGE=rhizome RUBYOPT=-r./spec/coverage_helper.rb bundle exec rspec -O /dev/null rhizome"
end

desc "Run CSI tests"
task "csi_spec" do
  sh "cd kubernetes/csi && bundle exec rspec"
end

desc "Update cli spec golden files"
task "update_cli_golden_files" do
  sh "mv spec/routes/api/cli/spec-output-files/*.txt spec/routes/api/cli/spec-output-files/.txt spec/routes/api/cli/golden-files/"
end

desc "Update svg spec golden files"
task "update_svg_golden_files" do
  sh "mv spec/lib/svg_chart-spec-output-files/*.svg spec/lib/svg_chart-golden-files/"
end

# Other

desc "Create admin account in production environment"
task "create_prod_admin_account", [:login] do |_, args|
  task_runner.call("production", "create_prod_admin_account", args[:login])
end

desc "Check generated SQL for parameterization"
task "check_query_parameterization" do
  require "rbconfig"
  sh({"CHECK_LOGGED_SQL" => "1"}, RbConfig.ruby, "-S", "rake", "frozen_sspec")
  sh(RbConfig.ruby, "bin/check_for_parameters", out: "sql_query_parameterization_analysis.txt")
end

desc "Check that model files work when required separately"
task "check_separate_requires" do
  require "rbconfig"
  sh({"RACK_ENV" => "test", "LOAD_FILES_SEPARATELY_CHECK" => "1"}, RbConfig.ruby, "-r", "./loader", "-e", "")
end

desc "Run monitor smoke test"
task :monitor_smoke_test do
  sh(RbConfig.ruby, "spec/monitor_smoke_test.rb")
end

desc "Run JavaScript tests using a headless browser"
task :javascript_test do
  sh(RbConfig.ruby, "spec/javascript_test.rb")
end

desc "Run respirate smoke tests"
task :respirate_smoke_test do
  # not partitioned, 1 process
  sh(RbConfig.ruby, "spec/respirate_smoke_test.rb")

  # not partitioned, 8 processes
  sh(RbConfig.ruby, "spec/respirate_smoke_test.rb", "1", "8")

  # 8-way partition, 8 processes
  sh(RbConfig.ruby, "spec/respirate_smoke_test.rb", "8")

  # 8-way partition, but only 7 processes. This simulates a crash/apoptosis
  # in a respirate process, checking that other processes pick up the slack.
  sh(RbConfig.ruby, "spec/respirate_smoke_test.rb", "8", "7")

  sh(RbConfig.ruby, "spec/aws_instance_terminator_smoke_test.rb")
end

desc "Report associations that can be removed and association options that should be added"
task :unused_associations_check do
  spec.call({"UNUSED_ASSOCIATIONS" => "1"})
  task_runner.call({"RACK_ENV" => "test", "UNUSED_ASSOCIATIONS" => "1", "FORCE_AUTOLOAD" => "1"}, "unused_associations_check")
end

desc "Run each spec file in a separate process"
task :spec_separate do
  require "rbconfig"
  require "open3"

  # Start the largest files first, so that a large file does not run alone at the end
  queue = Queue.new
  Dir["spec/**/*_spec.rb"].sort_by { -File.size(it) }.each { queue << it }
  queue.close

  processes = auto_parallel_tests.call ? Integer(nproc.call) : 1
  failures = []
  mutex = Mutex.new
  Array.new(processes) do |i|
    Thread.new do
      env = (processes > 1) ? {"TEST_ENV_NUMBER" => (i + 1).to_s} : {}
      while (file = queue.pop)
        output, status = Open3.capture2e(env, RbConfig.ruby, "-w", "-S", "rspec", file)
        mutex.synchronize do
          print output
          failures << file unless status.success?
        end
      end
    end
  end.each(&:join)

  if failures.empty?
    puts "All files passed"
  else
    puts "Failures in:", failures.sort
    exit 1
  end
end

desc "Check for one admin model spec for each model"
task :check_missing_admin_model_specs do
  model_files = Dir["model/**/*.rb"]
  model_files.select! { File.read(it).include?("ResourceMethods") }
  model_files.map! { File.basename(it) }
  spec_files = Dir["spec/routes/web/admin/model/*_spec.rb"].map! { File.basename(it).gsub("_spec.rb", ".rb") }
  missing_files = model_files - spec_files
  unless missing_files.empty?
    puts "Models missing admin model specs:", missing_files
    exit 1
  end
end

cli_version = lambda do
  # Bump version for new releases
  File.read("cli/version.txt").chomp
end

write_cli_makefile = lambda do |filename, version = cli_version.call|
  File.write(filename, "all:\n\tgo build -ldflags '-X main.version=#{version}' -tags osusergo,netgo")
end

desc "Compile cli/ubi binary for current platform"
task "ubi" do
  sh("cd cli && go build -ldflags '-X main.version=#{cli_version.call}' -tags osusergo,netgo")
end

desc "Update ubicloud/cli checkout in ../cli"
task "cli-sync" do
  Dir.chdir("cli") do
    FileUtils.cp(%w[README.md go.mod ubi.go version.txt].freeze, "../../cli/")
  end
  FileUtils.cp("LICENSE", "../cli/")
  write_cli_makefile.call("../cli/Makefile")
end

desc "Build release files for cli/ubi"
task "ubi-release" do
  version = cli_version.call

  Dir.chdir("cli") do
    FileUtils.rm_f("ubi")

    os_list = %w[linux windows darwin].freeze
    arch_list = %w[amd64 arm64 386].freeze
    os_list.each do |os|
      arch_list.each do |arch|
        next if os == "darwin" && arch == "386"
        next if os == "windows" && arch == "386" # Windows Defender falsely flags as Trojan:Win32/Bearfoos.A!ml

        filename = "ubi-#{os}-#{arch}-#{version}"
        exe_filename = "ubi#{".exe" if os == "windows"}"

        sh("env GOOS=#{os} GOARCH=#{arch} go build -ldflags '-s -w -X main.version=#{version}' -o #{exe_filename} -tags osusergo,netgo")

        if os == "windows"
          sh("zip", "#{filename}.zip", "ubi.exe")
        else
          sh("tar", "zcf", "#{filename}.tar.gz", "ubi")
        end
        File.delete(exe_filename)
      end
    end

    tarball_dir = "ubi-#{version}"
    Dir.mkdir(tarball_dir)
    sh "cp", "version.txt", "ubi.go", "go.mod", tarball_dir
    write_cli_makefile.call(File.join(tarball_dir, "Makefile"), version)
    FileUtils.rm_f("#{tarball_dir}.tar.gz")
    sh "tar", "zcf", "#{tarball_dir}.tar.gz", tarball_dir
    FileUtils.rm_rf(tarball_dir)
  end
end

desc "Regenerate screenshots for documentation site"
task "screenshots" do
  sh("bundle", "exec", "ruby", "bin/regen-screenshots")
end

desc "Annotate Sequel models"
task "annotate" do
  task_runner.call("test", "annotate")
end

desc "Build sdk gem"
task "build-sdk-gem" do
  sh("cd sdk/ruby && gem build ubicloud.gemspec")
end

desc "Open a new shell allowing use of by for speeding up tests"
task "by" do
  by_path = "bin/by"

  require "rbconfig"

  by_content = File.binread(Gem.activate_bin_path("by", "by"))
  by_content.sub!(/\A#!.*/, "#!#{RbConfig.ruby} --disable-gems")
  File.binwrite(by_path, by_content)
  sh({"PATH" => "#{__dir__}/bin:#{ENV["PATH"]}"}, "bundle", "exec", "by-session", "./.by-session-setup.rb")
ensure
  File.delete(by_path) if File.file?(by_path)
end

namespace :assets do
  desc "Update assets file timestamp to ensure deployments pick up changes"
  task :precompile do
    require_relative "loader"
    require_relative "clover"
    Clover.compile_assets
  end
end

namespace :linter do
  desc "Run Rubocop"
  task :rubocop do
    sh "BUNDLE_WITH=rubocop bundle exec rubocop"
  end

  desc "Run Brakeman (requires: gem install brakeman)"
  task :brakeman do
    require "bundler"
    # Brakeman is not in the Gemfile, so run it outside the bundle.
    Bundler.with_unbundled_env do
      sh "brakeman --quiet --force-scan --run-all-checks --no-exit-on-warn"
    end
  end

  desc "Run Herb linter and formatter"
  task :erb_formatter do
    sh "npx @herb-tools/formatter >/dev/null 2>&1"
    # sh "npx @herb-tools/linter --no-color --fix --fix-unsafely"
  end

  desc "Run golangci-lint"
  task :go do
    sh "golangci-lint run cli/ubi.go"
  end

  desc "Validate, lint, format OpenAPI YAML file"
  task :openapi do
    sh "npx redocly lint openapi/openapi.yml --config openapi/redocly.yml"
    sh "npx @stoplight/spectral-cli lint openapi/openapi.yml --fail-severity=warn --ruleset openapi/.spectral.yml"
    sh "npx openapi-format openapi/openapi.yml --configFile openapi/openapi_format.yml"
  end

  desc "Check for potentially unsafe <%== usage in ERB templates"
  task :xss_check do
    puts "Checking for potentially unsafe <%== usage in ERB templates..."

    # Patterns that are considered safe (already escaped)
    # Add additional patterns here as needed
    safe_patterns = [
      /@?[a-z_]+_(html|tag)( *)?\z/,
      /rodauth\.[a-z_]+_(additional_form_tags|footer|explanatory_text)/,
      "allow_unescaped(",
      "assets(",
      "f.button(",
      "f.input(",
      "form(",
      "hidden_inputs(",
      "html_attrs(",
      "linkify_ubids(",
      "part(",
      "render(",
      "rodauth.add_recovery_codes_heading",
      "rodauth.otp_qr_code",
      "yield",
      "SvgChart.render(",
    ]
    safe_regexp = /\A\s*(?:#{Regexp.union(safe_patterns)})/m

    findings = []
    erb_files = Dir.glob("views/**/*.erb")

    erb_files.each do |file|
      content = File.read(file)
      lines = content.lines

      # Find all <%== occurrences (including multi-line)
      content.scan(/<%==\s*(.+?)\s*%>/m) do |match|
        tag_content = match[0]

        next if safe_regexp.match?(tag_content)

        # Find the line number where this tag starts
        offset = Regexp.last_match.begin(0)
        line_number = content[0...offset].count("\n") + 1

        # Extract the line for display (handle multi-line by showing first line + ...)
        display_content = tag_content.gsub(/\s+/, " ").strip
        display_content = "#{display_content[0...100]}..." if display_content.length > 100

        findings << {
          file:,
          line: line_number,
          content: display_content,
          full_line: lines[line_number - 1].strip,
        }
      end
    end

    if findings.empty?
      puts "✓ No potentially unsafe <%== usage found"
    else
      puts "⚠ Found #{findings.size} potentially unsafe <%== usage(s):\n\n"

      findings.each do |finding|
        puts "#{finding[:file]}:#{finding[:line]}"
        puts "  Content: #{finding[:content]}"
        puts "  Line: #{finding[:full_line]}"
        puts
      end

      puts "If any of these are safe (already escaped), add them to the safe_patterns array in the rake task."
      exit 1
    end
  end

  desc "Check for potentially unsafe overrides of methods"
  task :cmd_exec do
    failure = false
    Dir.glob("spec/**/*.rb").each do |file|
      number = 0
      File.foreach(file) do |line|
        number += 1
        cmds = Regexp.union(%w[cmd exec! kubectl rootish_ssh run_query].freeze)
        if /\(:#{cmds}|instance_double\(.*#{cmds}: |Excon\.stub/.match?(line)
          failure = true
          warn "Potentially insecure method override: #{file}:#{number}: #{line}"
        end
      end
    end

    # Rhizome specs must mock the underlying _run_command instead of r,
    # so that r's command-building/checking logic is actually exercised.
    Dir.glob("rhizome/*/spec/**/*.rb").each do |file|
      number = 0
      File.foreach(file) do |line|
        number += 1
        if line.include?("(:r)")
          failure = true
          warn "Potentially insecure method override: #{file}:#{number}: #{line}"
        end
      end
    end

    exit(failure ? 1 : 0)
  end
end

desc "Run all linters"
task linter: ["rubocop", "erb_formatter", "openapi", "go", "xss_check", "cmd_exec"].map { "linter:#{it}" }

namespace :terraform do
  terraform_env = lambda do
    require_relative "loader"
    require_relative "lib/terraform_generator"
    TerraformGenerator.load_definitions!
  end

  # Generator for the terraform provider's Go source; see
  # doc/terraform-generator-architecture.md.
  desc "Show generated-vs-current diff for a resource's datasource"
  task :diff, [:resource] do |_, args|
    terraform_env.call
    puts TerraformGenerator::Emit.datasource_diff(args[:resource].to_sym)
  end

  desc "Regenerate every resource into the provider checkout"
  task :generate_all do
    terraform_env.call
    TerraformGenerator.resources.each_key { TerraformGenerator::Emit.write_all(it) }
  end

  desc "Drift guard: fail unless every generated artifact matches a fresh render"
  task :check do
    terraform_env.call
    emit = TerraformGenerator::Emit
    stale = []
    fresh = {}
    TerraformGenerator.resources.each_key do |name|
      TerraformGenerator[name].emitted_kinds.each do |kind|
        path = emit.send(:"#{kind}_path", name)
        fresh[path] = emit.send(:"#{kind}_source", name)
      end
    end
    fresh[File.join(emit.provider_repo, "internal", "provider", "gen_support.go")] = emit::GEN_SUPPORT
    fresh.merge!(emit.scaffold_sources)
    TerraformGenerator.resources.each_key do |name|
      d = TerraformGenerator[name]
      fresh.merge!(TerraformGenerator::Emit::Declarations.sources(d))
    end
    fresh.each do |path, want|
      stale << path unless File.exist?(path) && File.read(path) == want
    end
    # Renames orphan their predecessors silently (the api_components
    # rename taught us); anything generated-looking outside the fresh
    # map is a failure.
    prov = File.join(emit.provider_repo, "internal", "provider")
    orphans = (Dir[File.join(prov, "*_gen.go")] + [File.join(prov, "gen_support.go")] +
        Dir[File.join(emit.provider_repo, "examples", "{resources,data-sources}", "ubicloud_*", "*.tf")])
      .reject { fresh.key?(it) }
    # Schema goldens are the authority, never regenerated here: fresh
    # derivation must match them, and every mismatch is a failure until
    # an explicit `rake terraform:goldens` records the intent.
    missing, drift = TerraformGenerator::Schema.golden_diff(TerraformGenerator.resources.keys)
    if stale.any? || drift.any? || missing.any? || orphans.any?
      stale.each { puts "stale: #{it}" }
      orphans.each { puts "orphan generated file: #{it}" }
      drift.each { puts "schema drift: #{it}" }
      missing.each { puts "no schema golden: #{it} (run rake terraform:goldens)" }
      abort "terraform:check FAILED (#{stale.length} stale, #{drift.length} drift, #{missing.length} ungoldened, #{orphans.length} orphans)"
    end
    puts "terraform:check clean (#{fresh.length} artifacts, schema goldens verified)"
  end

  desc "One command to true terraform up after clover changes: regenerate, goldens, wire goldens, docs, verify"
  task :true_up do
    terraform_env.call
    TerraformGenerator.resources.each_key { TerraformGenerator::Emit.write_all(it) }
    # Invoking true_up IS the intent; the ratification artifact is the
    # provider diff printed below, goldens included. Report only real
    # movement.
    gp = TerraformGenerator::Schema.goldens_path
    before = File.exist?(gp) ? File.read(gp) : ""
    TerraformGenerator::Schema.write_goldens!(TerraformGenerator.resources.keys)
    puts "schema goldens: #{(File.read(gp) == before) ? "unchanged" : "UPDATED - review the diff"}"
    provider = TerraformGenerator::Emit.provider_repo
    sh("bash", "-c", "cd #{provider} && " \
      "GOTOOLCHAIN=local UPDATE_WIRE_GOLDENS=1 go test ./internal/provider/ -run TestWireGoldens && " \
      "GOTOOLCHAIN=local go test ./internal/provider/ > /dev/null && echo 'wire goldens + unit tests: ok'")
    # The Go test updated the module's copy; the clover-owned file is
    # the authority, so carry any movement back and say so.
    wire_module = File.join(provider, "internal", "provider", "testdata", "wire_goldens.json")
    wire_owned = TerraformGenerator::Schema.wire_goldens_path
    if File.read(wire_module) == File.read(wire_owned)
      puts "wire goldens: unchanged"
    else
      FileUtils.cp(wire_module, wire_owned)
      puts "wire goldens: UPDATED - review the diff"
    end
    Rake::Task["terraform:docs"].invoke
    Rake::Task["terraform:check"].invoke
    if File.directory?(File.join(provider, ".git"))
      pending = `git -C #{provider} status --short`.strip
      puts(pending.empty? ? "terraform:true_up - nothing to commit; already trued up" : "terraform:true_up - commit these in the provider repo:\n#{pending}")
    else
      puts "terraform:true_up - module at #{provider}"
    end
    puts "then: spec/terraform/run"
  end

  desc "Regenerate provider registry docs (tfplugindocs)"
  task :docs do
    require_relative "loader"
    require_relative "lib/terraform_generator"
    provider = TerraformGenerator::Emit.provider_repo
    # tfplugindocs fetches terraform through hc-install. A
    # network-restricted environment can point UBICLOUD_TF_HCINSTALL_SHIM
    # at a local replacement module that resolves the terraform already
    # on PATH; the resulting go.work is local to the generated module.
    if (shim = ENV["UBICLOUD_TF_HCINSTALL_SHIM"])
      File.write(File.join(provider, "go.work"), "go 1.26.0\n\nuse .\n\nreplace github.com/hashicorp/hc-install => #{shim}\n")
    end
    sh("bash", "-c", "cd #{provider} && " \
      "GOTOOLCHAIN=local go run github.com/hashicorp/terraform-plugin-docs/cmd/tfplugindocs generate -provider-name ubicloud")
  end

  desc "Record current schema derivation as the goldens (reviewed intent)"
  task :goldens do
    terraform_env.call
    written = TerraformGenerator::Schema.write_goldens!(TerraformGenerator.resources.keys)
    puts written.any? ? "goldens updated: #{written.join(", ")}" : "goldens unchanged"
    puts TerraformGenerator::Schema.goldens_path
  end

  desc "Generate a resource's datasource into the provider repo"
  task :generate, [:resource] do |_, args|
    terraform_env.call
    puts TerraformGenerator::Emit.write_all(args[:resource].to_sym)
  end
end

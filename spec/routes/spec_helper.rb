# frozen_string_literal: true

require_relative "../spec_helper"
raise "test database doesn't end with test" if DB.opts[:database] && !/test\d*\z/.match?(DB.opts[:database])

require "rack/test"
require "argon2"

TEST_USER_EMAIL = "user@example.com"
TEST_USER_PASSWORD = "Secret@Password123"
TEST_LOCATION = "eu-central-h1"

# When PROCESS_TYPE = web Net:SSH already fails,
# break Net::SSH for these tests when PROCESS_TYPE guard not in effect
unless ENV["PROCESS_TYPE"] == "web"
  NetSsh::WarnUnsafe::Sshable.class_eval do
    alias_method :cmd_without_route_guard, :cmd

    def cmd(...)
      raise "SSH usage is not allowed in route specs" if Thread.current[:route_spec]
      cmd_without_route_guard(...)
    end
  end
end

if ENV["CHECK_HTTP_REQUEST_INSIDE_TRANSACTION"]
  module HttpInTransactionChecker
    HTTP_CLIENT_DOUBLE_RE = /\A(?:Aws::|Stripe::|CloudflareClient\z|Minio::Client\z|Octokit::Client\z|Parseable::Client\z|VictoriaMetrics::Client\z)/
    class Error < StandardError; end

    def self.check(desc)
      if DB.synchronize { DB.send(:in_savepoint?, it) }
        desc = "#{desc} inside database transaction"
        backtrace = caller(2).grep_v(%r{/(?:gems|lib/ruby)/})

        if ENV["CHECK_HTTP_REQUEST_INSIDE_TRANSACTION"] == "raise"
          raise(Error, desc, backtrace)
        else
          warn(desc, backtrace)
        end
      end
    end

    # Requests using WebMock (e.g. Net::HTTP, Excon)
    WebMock.globally_stub_request do |request|
      check("HTTP #{request.method.upcase} #{request.uri}")
      nil
    end

    # Requests to AWS clients using stub_responses, which bypass WebMock
    module AwsRequest
      def send_request(...)
        HttpInTransactionChecker.check("AWS #{context.operation_name}") if context.config.stub_responses
        super
      end
    end
    require "aws-sdk-ec2"
    Seahorse::Client::Request.prepend(AwsRequest)

    # Calls to instance_double of HTTP client classes
    module VerifyingProxy
      def message_received(message, ...)
        desc = @doubled_module.description
        HttpInTransactionChecker.check("#{desc}##{message}") if HTTP_CLIENT_DOUBLE_RE.match?(desc)
        super
      end
    end
    RSpec::Mocks::VerifyingProxy.prepend(VerifyingProxy)
  end
end

RSpec.configure do |config|
  config.include Rack::Test::Methods

  config.before { |example| Thread.current[:route_spec] = true if example.metadata[:file_path].include?("spec/routes/") }
  config.after { Thread.current[:route_spec] = nil }

  class RSpec::Matchers::DSL::Matcher
    def self.error_response_matcher(expected_state, expected_message, expected_details, nested_error)
      message_path = nested_error ? ["error", "message"] : ["message"]
      details_path = nested_error ? ["error", "details"] : ["details"]

      match do |response|
        return false if response.body.empty?

        parsed_body = JSON.parse(response.body)

        message_match = case expected_message
        when nil
          true
        when String
          parsed_body.dig(*message_path) == expected_message
        when Regexp
          expected_message.match?(parsed_body.dig(*message_path))
        end

        response.status == expected_state &&
          message_match &&
          (expected_details.nil? || parsed_body.dig(*details_path) == expected_details)
      end

      failure_message do |response|
        parsed_body = response.body.empty? ? {} : JSON.parse(response.body)
        <<~MESSAGE
          #{"expected: ".rjust(16)}#{expected_state}#{expected_message && " - #{expected_message}"}#{expected_details && " - #{expected_details}"}
          #{"got: ".rjust(16)}#{response.status}#{expected_message && " - #{parsed_body.dig(*message_path)}"}#{expected_details && " - #{parsed_body.dig(*details_path)}"}
        MESSAGE
      end
    end
  end

  RSpec::Matchers.define :have_api_error do |expected_state, expected_message, expected_details|
    error_response_matcher(expected_state, expected_message, expected_details, true)
  end

  RSpec::Matchers.define :have_runtime_error do |expected_state, expected_message, expected_details|
    error_response_matcher(expected_state, expected_message, expected_details, false)
  end

  RACK_TEST_APP = if Config.frozen_test?
    Clover.app
  else
    backtrace_filter = %r{\A#{Regexp.escape(Dir.pwd)}/(?!spec/)}
    lambda do |env|
      DB.detect_duplicate_queries(backtrace_filter:) do
        Clover.app.call(env)
      end
    end
  end

  config.include(Module.new do
    def app
      RACK_TEST_APP
    end

    def last_response
      lr = super

      if lr && !lr.instance_variable_get(:@body_checked)
        lr.instance_variable_set(:@body_checked, true)
        if (match = lr.body.match(/(?<=(.{50}\W))(et[a-z0-9]{24})(?=(\W.{50}))/m))
          unless match[1].match?(/otp_raw_secret|csrf/)
            raise "response body contains TYPE_ETC ubid: #{match.captures.inspect}"
          end
        end
      end

      lr
    end

    def create_account(email = TEST_USER_EMAIL, password = TEST_USER_PASSWORD, with_project: true, enable_otp: false, enable_webauthn: false)
      hash = Argon2::Password.new({
        t_cost: 1,
        m_cost: 5,
        secret: Config.clover_session_secret,
      }).create(password)

      account = Account.create(email:, status_id: 2)
      DB[:account_password_hashes].insert(id: account.id, password_hash: hash)
      if enable_otp
        DB[:account_otp_keys].insert(id: account.id, key: "oth555fnbrrfbi3nu2gksjxh63n2xofh")
      end
      if enable_webauthn
        DB[:account_webauthn_keys].insert(account_id: account.id, webauthn_id: "mKH7k5", public_key: "public-key", sign_count: 1, name: "test_key")
      end

      account.create_project_with_default_policy("Default") if with_project
      account
    end

    def create_private_location(project:)
      loc = Location.create(
        name: "us-west-2",
        display_name: "aws-us-west-2",
        ui_name: "aws-us-west-2",
        visible: true,
        provider: "aws",
        project_id: project.id,
      )

      LocationCredentialAws.create(
        access_key: "access-key-id",
        secret_key: "secret-access-key",
      ) { it.id = loc.id }
      LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
      loc
    end

    def create_gcp_private_subnet(vpc, name, octet)
      ps = PrivateSubnet.create(name:, location_id: vpc.location_id, project_id: vpc.project_id, net4: "10.0.#{octet}.0/26", net6: "fdfa:b5aa:14a3:#{octet}::/64")
      vpc.add_private_subnet(ps)
      ps
    end

    # A PostgreSQL resource in a subnet of its own in the VPC, with one
    # server. A GCP private link service takes it only with dual_nic, which
    # gives the server's VM a management NIC.
    def create_gcp_postgres_resource(vpc, name, octet, dual_nic: true)
      ps = create_gcp_private_subnet(vpc, "#{name}-subnet", octet)
      pg = PostgresResource.create(name:, project_id: vpc.project_id, location_id: vpc.location_id, private_subnet_id: ps.id, target_vm_size: "standard-2", target_storage_size_gib: 128, target_version: "16", superuser_password: "x")
      vm = create_vm(project_id: vpc.project_id, location_id: vpc.location_id, name: "#{name}-vm")
      nics = [["nic", 5, false]]
      nics << ["mgmt-nic", 6, true] if dual_nic
      nics.each do |suffix, host, is_management|
        Nic.create(private_subnet_id: ps.id, vm_id: vm.id, name: "#{name}-#{suffix}", private_ipv4: "10.0.#{octet}.#{host}", private_ipv6: "fdfa:b5aa:14a3:#{octet}::#{host}", mac: "00:00:00:00:0#{octet}:0#{host}", state: "active", is_management:)
      end
      PostgresServer.create(timeline: create_postgres_timeline(location_id: vpc.location_id), resource: pg, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
      pg
    end

    def create_minio_cluster_for_blob_storage
      allow(Config).to receive(:minio_host_name).and_return("minio.test")
      DnsZone.create(project_id: Config.postgres_service_project_id, name: "minio.test")
      MinioCluster.create(
        project_id: Config.postgres_service_project_id,
        location_id: Location::HETZNER_FSN1_ID,
        name: "walg-minio",
        admin_user: "admin",
        admin_password: "password",
        root_cert_1: "dummy-certs",
      )
    end
  end)
end

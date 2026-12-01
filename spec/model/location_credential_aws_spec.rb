# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe LocationCredentialAws do
  subject(:location_credential_aws) {
    described_class.create_with_id(location.id, assume_role: "assume-role")
  }

  let(:location) {
    Location.create(
      name: "test-location",
      display_name: "display-name",
      ui_name: "ui-name",
      visible: true,
      provider: "aws",
    )
  }

  it "uses Aws::AssumeRoleCredentials when assume_role set" do
    expect(Aws::AssumeRoleCredentials).to receive(:new).with(role_arn: "assume-role", role_session_name: Config.aws_role_session_name)
    location_credential_aws.credentials
  end

  it "uses Aws::Credentials when access_key and secret_key set" do
    key_location = Location.create(
      name: "test-location-keys",
      display_name: "display-name-keys",
      ui_name: "ui-name-keys",
      visible: true,
      provider: "aws",
    )
    lca = described_class.create_with_id(key_location.id, access_key: "test-key", secret_key: "test-secret")
    expect(Aws::Credentials).to receive(:new).with("test-key", "test-secret")
    lca.credentials
  end

  it "gets account id from sts" do
    sts_client = Aws::STS::Client.new(stub_responses: true)
    expect(Aws::STS::Client).to receive(:new).and_return(sts_client).at_least(:once)
    sts_client.stub_responses(:get_caller_identity, {account: "account-id"})
    expect(location_credential_aws.aws_iam_account_id).to eq("account-id")
  end

  it "returns an EC2 client" do
    creds = instance_double(Aws::AssumeRoleCredentials)
    expect(Aws::AssumeRoleCredentials).to receive(:new).and_return(creds)
    ec2_client = instance_double(Aws::EC2::Client)
    expect(Aws::EC2::Client).to receive(:new).with(region: "test-location", credentials: creds).and_return(ec2_client)
    expect(location_credential_aws.client).to be(ec2_client)
  end

  it "lists the regions enabled in the account" do
    creds = instance_double(Aws::AssumeRoleCredentials)
    expect(Aws::AssumeRoleCredentials).to receive(:new).and_return(creds)
    ec2_client = Aws::EC2::Client.new(stub_responses: true)
    expect(Aws::EC2::Client).to receive(:new).with(region: "test-location", credentials: creds).and_return(ec2_client)
    ec2_client.stub_responses(:describe_regions, regions: [{region_name: "us-west-2"}, {region_name: "eu-west-1"}])
    expect(location_credential_aws.enabled_regions).to eq ["us-west-2", "eu-west-1"]
  end

  it "returns an IAM client" do
    creds = instance_double(Aws::AssumeRoleCredentials)
    expect(Aws::AssumeRoleCredentials).to receive(:new).and_return(creds)
    iam_client = instance_double(Aws::IAM::Client)
    expect(Aws::IAM::Client).to receive(:new).with(region: "test-location", credentials: creds).and_return(iam_client)
    expect(location_credential_aws.iam_client).to be(iam_client)
  end

  describe "#check_byoc_keys" do
    subject(:credential) { described_class.create_with_id(location.id, access_key: "AKIATESTTESTTESTTEST", secret_key: "test-secret-key") }

    let(:location) {
      Location.create(
        name: "us-west-2",
        display_name: "us-west-2",
        ui_name: "us-west-2",
        visible: true,
        provider: "aws",
      )
    }
    let(:user_arn) { "arn:aws:iam::123456789012:user/ubicloud" }

    it "lists the 82 permissions the BYOC setup requires" do
      actions = described_class::BYOC_REQUIRED_ACTIONS
      expect(actions.size).to eq(82)
      expect(actions.uniq.size).to eq(82)
      expect(actions).to all(match(/\A(iam|ec2|s3):[A-Za-z0-9]+\z/))
      expect(actions.map { it.split(":").first }.tally).to eq({"iam" => 27, "ec2" => 47, "s3" => 8})
    end

    it "returns nil for keys with the required permissions" do
      sts, iam, ec2 = expect_valid_aws_byoc_keys(location.name)
      expect(credential.check_byoc_keys).to be_nil
      expect(sts.api_requests.map { it[:operation_name] }).to eq([:get_caller_identity])
      expect(iam.api_requests.first[:params]).to eq(
        policy_source_arn: user_arn,
        action_names: described_class::BYOC_REQUIRED_ACTIONS,
        context_entries: [{context_key_name: "aws:RequestedRegion", context_key_values: [location.name], context_key_type: "string"}],
      )
      expect(ec2.api_requests.map { it[:operation_name] }).to eq([:describe_availability_zones])
    end

    ["InvalidClientTokenId", "SignatureDoesNotMatch"].each do |error_code|
      it "reports keys AWS does not accept with #{error_code}" do
        sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
        sts.stub_responses(:get_caller_identity, error_code)
        expect(Aws::IAM::Client).not_to receive(:new)
        expect(Aws::EC2::Client).not_to receive(:new)
        expect(credential.check_byoc_keys).to eq("AWS did not accept this access key and secret key. Check both values and that the access key is active.")
      end
    end

    it "reports the account root user" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, arn: "arn:aws:iam::123456789012:root")
      expect(Aws::IAM::Client).not_to receive(:new)
      expect(Aws::EC2::Client).not_to receive(:new)
      expect(credential.check_byoc_keys).to eq("This access key belongs to the AWS account root user. Create a dedicated IAM user for Ubicloud and use its access key.")
    end

    it "reports a user that cannot simulate policies" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, arn: user_arn)
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      iam.stub_responses(:simulate_principal_policy, "AccessDenied")
      expect(Aws::EC2::Client).not_to receive(:new)
      expect(credential.check_byoc_keys).to eq("The IAM user is not allowed to call iam:SimulatePrincipalPolicy, which Ubicloud uses to check the user's permissions. Add it to the user's policy.")
    end

    it "reports the permissions the user is missing" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, arn: user_arn)
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      denied = {"iam:CreateUser" => "explicitDeny", "ec2:RunInstances" => "implicitDeny"}
      evaluation_results = described_class::BYOC_REQUIRED_ACTIONS.filter_map do |action|
        next if action == "s3:CreateBucket"
        {eval_action_name: action, eval_decision: denied.fetch(action, "allowed")}
      end
      iam.stub_responses(:simulate_principal_policy, evaluation_results:)
      expect(Aws::EC2::Client).not_to receive(:new)
      expect(credential.check_byoc_keys).to eq("The IAM user is missing these permissions: iam:CreateUser, ec2:RunInstances, s3:CreateBucket")
    end

    it "checks every page of the simulation" do
      _, iam, = expect_valid_aws_byoc_keys(location.name)
      first_page, second_page = described_class::BYOC_REQUIRED_ACTIONS.each_slice(41).map do |actions|
        actions.map { {eval_action_name: it, eval_decision: "allowed"} }
      end
      iam.stub_responses(:simulate_principal_policy, [
        {evaluation_results: first_page, is_truncated: true, marker: "m1"},
        {evaluation_results: second_page, is_truncated: false},
      ])
      expect(credential.check_byoc_keys).to be_nil
      expect(iam.api_requests.map { it[:params][:marker] }).to eq([nil, "m1"])
    end

    ["AuthFailure", "UnauthorizedOperation", "OptInRequired"].each do |error_code|
      it "reports an unusable region when EC2 returns #{error_code}" do
        _, _, ec2 = expect_valid_aws_byoc_keys(location.name)
        ec2.stub_responses(:describe_availability_zones, error_code)
        expect(credential.check_byoc_keys).to eq("AWS refused an EC2 request with these keys in #{location.name}. Check that the region is enabled for the AWS account and that no organization policy blocks it.")
      end
    end

    it "raises when AWS cannot be reached" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, Seahorse::Client::NetworkingError.new(SocketError.new("boom")))
      expect(Aws::IAM::Client).not_to receive(:new)
      expect(Aws::EC2::Client).not_to receive(:new)
      expect { credential.check_byoc_keys }.to raise_error(Seahorse::Client::NetworkingError)
    end

    it "raises when IAM throttles the simulation" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, arn: user_arn)
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      iam.stub_responses(:simulate_principal_policy, "Throttling")
      expect(Aws::EC2::Client).not_to receive(:new)
      expect { credential.check_byoc_keys }.to raise_error(Aws::IAM::Errors::Throttling)
    end

    it "raises when EC2 rate limits the request" do
      _, _, ec2 = expect_valid_aws_byoc_keys(location.name)
      ec2.stub_responses(:describe_availability_zones, "RequestLimitExceeded")
      expect { credential.check_byoc_keys }.to raise_error(Aws::EC2::Errors::RequestLimitExceeded)
    end
  end
end

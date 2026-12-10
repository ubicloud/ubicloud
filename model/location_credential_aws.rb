# frozen_string_literal: true

require_relative "../model"
require "aws-sdk-ec2"
require "aws-sdk-elasticloadbalancingv2"
require "aws-sdk-iam"

class LocationCredentialAws < Sequel::Model
  plugin ResourceMethods, referencing: UBID::TYPE_LOCATION, encrypted_columns: [:access_key, :secret_key]
  many_to_one :location, key: :id

  BYOC_REQUIRED_ACTIONS = {
    "iam" => %w[
      AddRoleToInstanceProfile
      AttachRolePolicy
      AttachUserPolicy
      CreateAccessKey
      CreateInstanceProfile
      CreatePolicy
      CreateRole
      CreateUser
      DeleteAccessKey
      DeleteInstanceProfile
      DeletePolicy
      DeleteRole
      DeleteUser
      DetachRolePolicy
      DetachUserPolicy
      GetInstanceProfile
      ListAccessKeys
      ListAttachedUserPolicies
      ListEntitiesForPolicy
      ListPolicies
      ListRolePolicies
      PassRole
      RemoveRoleFromInstanceProfile
      TagInstanceProfile
      TagPolicy
      TagRole
      TagUser
    ],
    "ec2" => %w[
      AllocateAddress
      AssignIpv6Addresses
      AssociateAddress
      AssociateRouteTable
      AttachInternetGateway
      AuthorizeSecurityGroupIngress
      CreateInternetGateway
      CreateNetworkInterface
      CreateRoute
      CreateSecurityGroup
      CreateSubnet
      CreateTags
      CreateVpc
      CreateVpcEndpoint
      CreateVpcPeeringConnection
      DeleteInternetGateway
      DeleteNetworkInterface
      DeleteRoute
      DeleteSubnet
      DeleteSecurityGroup
      DeleteVpc
      DeleteVpcEndpoints
      DeleteVpcPeeringConnection
      DescribeAddresses
      DescribeAvailabilityZones
      DescribeInstances
      DescribeInstanceStatus
      DescribeInternetGateways
      DescribeNetworkInterfaces
      DescribeRouteTables
      DescribeSecurityGroups
      DescribeSubnets
      DescribeVpcEndpoints
      DescribeVpcPeeringConnections
      DescribeVpcs
      DetachInternetGateway
      ModifyNetworkInterfaceAttribute
      ModifySubnetAttribute
      ModifyVpcAttribute
      ModifyVpcPeeringConnectionOptions
      RejectVpcPeeringConnection
      ReleaseAddress
      ReplaceRoute
      RevokeSecurityGroupEgress
      RevokeSecurityGroupIngress
      RunInstances
      TerminateInstances
    ],
    "s3" => %w[
      CreateBucket
      DeleteBucket
      DeleteObject
      ListBucket
      ListBucketMultipartUploads
      PutBucketPolicy
      PutLifecycleConfiguration
      TagResource
    ],
  }.flat_map { |service, actions| actions.map { "#{service}:#{it}" } }.freeze

  # keeps the whole check well inside the strand lease
  KEY_CHECK_CLIENT_OPTIONS = {http_open_timeout: 2, http_read_timeout: 7, retry_limit: 0, max_attempts: 1}.freeze

  def check_byoc_keys
    options = {credentials:, **KEY_CHECK_CLIENT_OPTIONS}

    arn = begin
      # us-east-1 is enabled in every account
      Aws::STS::Client.new(region: "us-east-1", **options).get_caller_identity.arn
    rescue Aws::STS::Errors::InvalidClientTokenId, Aws::STS::Errors::SignatureDoesNotMatch
      return "AWS did not accept this access key and secret key. Check both values and that the access key is active."
    end
    return "This access key belongs to the AWS account root user. Create a dedicated IAM user for Ubicloud and use its access key." if arn.end_with?(":root")

    allowed = begin
      Aws::IAM::Client.new(region: "us-east-1", **options)
        .simulate_principal_policy(policy_source_arn: arn, action_names: BYOC_REQUIRED_ACTIONS, context_entries: [{context_key_name: "aws:RequestedRegion", context_key_values: [location.name], context_key_type: "string"}])
        .flat_map { |page| page.evaluation_results.filter_map { it.eval_action_name if it.eval_decision == "allowed" } }
    rescue Aws::IAM::Errors::AccessDenied
      return "The IAM user is not allowed to call iam:SimulatePrincipalPolicy, which Ubicloud uses to check the user's permissions. Add it to the user's policy."
    end
    missing = BYOC_REQUIRED_ACTIONS - allowed
    return "The IAM user is missing these permissions: #{missing.join(", ")}" unless missing.empty?

    begin
      Aws::EC2::Client.new(region: location.name, **options).describe_availability_zones
    rescue Aws::EC2::Errors::AuthFailure, Aws::EC2::Errors::UnauthorizedOperation, Aws::EC2::Errors::OptInRequired
      return "AWS refused an EC2 request with these keys in #{location.name}. Check that the region is enabled for the AWS account and that no organization policy blocks it."
    end
    nil
  end

  def credentials
    @credentials ||= if assume_role
      Aws::AssumeRoleCredentials.new(role_arn: assume_role, role_session_name: Config.aws_role_session_name)
    else
      Aws::Credentials.new(access_key, secret_key)
    end
  end

  def client
    @client ||= Aws::EC2::Client.new(region: location.name, credentials:)
  end

  def iam_client
    @iam_client ||= Aws::IAM::Client.new(region: location.name, credentials:)
  end

  def elbv2_client
    @elbv2_client ||= Aws::ElasticLoadBalancingV2::Client.new(region: location.name, credentials:)
  end

  def aws_iam_account_id
    @account_id ||= Aws::STS::Client.new(region: location.name, credentials:).get_caller_identity.account
  end

  def enabled_regions
    client.describe_regions.regions.map(&:region_name)
  end
end

# Table: location_credential_aws
# Columns:
#  id          | uuid | PRIMARY KEY
#  access_key  | text |
#  secret_key  | text |
#  assume_role | text |
# Indexes:
#  location_credential_aws_pkey | PRIMARY KEY btree (id)
# Check constraints:
#  location_credential_aws_single_auth_mechanism | (access_key IS NOT NULL AND secret_key IS NOT NULL AND assume_role IS NULL OR access_key IS NULL AND secret_key IS NULL AND assume_role IS NOT NULL)
# Foreign key constraints:
#  location_credential_aws_id_fkey | (id) REFERENCES location(id)

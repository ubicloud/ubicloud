# frozen_string_literal: true

require_relative "../model"
require "google/cloud/compute/v1"
require "google/cloud/storage"
require "google/apis/cloudresourcemanager_v3"
require "google/apis/iam_v1"
require "google/apis/iap_v1"
require "googleauth"

class LocationCredentialGcp < Sequel::Model
  V1 = Google::Cloud::Compute::V1
  CLOUD_PLATFORM_SCOPE = "https://www.googleapis.com/auth/cloud-platform"
  API_TIMEOUT = 8
  TOKEN_TIMEOUT = 3
  STORAGE_RETRY_WINDOW = 20

  plugin ResourceMethods, referencing: UBID::TYPE_LOCATION, encrypted_columns: [:credentials_json]

  def zones_client
    @zones_client ||= V1::Zones::Rest::Client.new(&config_block)
  end

  def subnetworks_client
    @subnetworks_client ||= V1::Subnetworks::Rest::Client.new(&config_block)
  end

  def zone_operations_client
    @zone_operations_client ||= V1::ZoneOperations::Rest::Client.new(&config_block)
  end

  def region_operations_client
    @region_operations_client ||= V1::RegionOperations::Rest::Client.new(&config_block)
  end

  def global_operations_client
    @global_operations_client ||= V1::GlobalOperations::Rest::Client.new(&config_block)
  end

  def addresses_client
    @addresses_client ||= V1::Addresses::Rest::Client.new(&config_block)
  end

  def compute_client
    @compute_client ||= V1::Instances::Rest::Client.new(&config_block)
  end

  def network_firewall_policies_client
    @network_firewall_policies_client ||= V1::NetworkFirewallPolicies::Rest::Client.new(&config_block)
  end

  def service_attachments_client
    @service_attachments_client ||= V1::ServiceAttachments::Rest::Client.new(&config_block)
  end

  def forwarding_rules_client
    @forwarding_rules_client ||= V1::ForwardingRules::Rest::Client.new(&config_block)
  end

  def region_backend_services_client
    @region_backend_services_client ||= V1::RegionBackendServices::Rest::Client.new(&config_block)
  end

  def region_health_checks_client
    @region_health_checks_client ||= V1::RegionHealthChecks::Rest::Client.new(&config_block)
  end

  def network_endpoint_groups_client
    @network_endpoint_groups_client ||= V1::NetworkEndpointGroups::Rest::Client.new(&config_block)
  end

  def crm_client
    @crm_client ||= api_service(Google::Apis::CloudresourcemanagerV3::CloudResourceManagerService.new)
  end

  def networks_client
    @networks_client ||= V1::Networks::Rest::Client.new(&config_block)
  end

  def regional_crm_client(region)
    @regional_crm_clients ||= {}
    @regional_crm_clients[region] ||= begin
      client = api_service(Google::Apis::CloudresourcemanagerV3::CloudResourceManagerService.new)
      client.root_url = "https://#{region}-cloudresourcemanager.googleapis.com/"
      client
    end
  end

  def storage_client
    @storage_client ||= Google::Cloud::Storage.new(
      project_id:,
      credentials: auth_credentials,
      timeout: API_TIMEOUT,
      max_elapsed_time: STORAGE_RETRY_WINDOW,
    )
  end

  def iam_client
    @iam_client ||= api_service(Google::Apis::IamV1::IamService.new)
  end

  def iap_client
    @iap_client ||= api_service(Google::Apis::IapV1::CloudIAPService.new)
  end

  private

  def config_block
    @config_block ||= proc do |config|
      config.credentials = auth_credentials
      config.rpcs.class.instance_methods(false).each { config.rpcs.public_send(it).timeout = API_TIMEOUT }
    end
  end

  def api_service(service)
    service.authorization = auth_credentials
    service.client_options.open_timeout_sec = API_TIMEOUT
    service.client_options.read_timeout_sec = API_TIMEOUT
    service.client_options.send_timeout_sec = API_TIMEOUT
    service
  end

  def auth_credentials
    @auth_credentials ||= if credentials_json
      Google::Auth::ServiceAccountCredentials.make_creds(
        json_key_io: StringIO.new(credentials_json),
        scope: CLOUD_PLATFORM_SCOPE,
        default_connection: Faraday.new(request: {timeout: TOKEN_TIMEOUT}),
      )
    else
      # source_credentials, not base_credentials: base_credentials re-scopes the
      # ADC to IAM_SCOPE, which yields no token under GKE Workload Identity and
      # fails generateAccessToken with 401 CREDENTIALS_MISSING.
      Google::Auth::ImpersonatedServiceAccountCredentials.make_creds(
        source_credentials: Google::Auth.get_application_default(CLOUD_PLATFORM_SCOPE),
        impersonation_url: "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/#{service_account_email}:generateAccessToken",
        scope: [CLOUD_PLATFORM_SCOPE],
      )
    end
  end
end

# Table: location_credential_gcp
# Columns:
#  id                    | uuid | PRIMARY KEY
#  project_id            | text | NOT NULL
#  service_account_email | text | NOT NULL
#  credentials_json      | text |
# Indexes:
#  location_credential_gcp_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  location_credential_gcp_id_fkey | (id) REFERENCES location(id)

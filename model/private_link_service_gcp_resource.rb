# frozen_string_literal: true

require_relative "../model"

class PrivateLinkServiceGcpResource < Sequel::Model
  many_to_one :private_link_service, key: :id, read_only: true
  many_to_one :gcp_vpc, read_only: true
  one_to_many :nat_subnets, class: :PrivateLinkServiceGcpNatSubnet, order: :cidr, read_only: true
  one_to_many :allowed_endpoints, class: :PrivateLinkServiceGcpAllowedEndpoint, order: [:position, :id], read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_PRIVATE_LINK_SERVICE

  # The ways an owner names consumers and the kind of row each is stored
  # as. A service holds one kind, as a GCP accept list does.
  CONSUMER_WAYS = {
    "psc_connection" => "endpoint",
    "endpoint" => "endpoint",
    "project" => "project",
    "network" => "network",
  }.freeze
  # The columns of an approved row besides its service, kind and position.
  CONSUMER_COLUMNS = [:psc_connection_id, :value, :connection_limit, :connected, :status, :description].freeze
  COMPUTE_URL_PREFIX = "https://www.googleapis.com/compute/v1/"
  DEFAULT_CONNECTION_LIMIT = 10
  CONSUMER_LABELS = {
    "psc_connection" => "PSC connection",
    "endpoint" => "PSC endpoint",
    "project" => "project",
    "network" => "VPC network",
  }.freeze
  KIND_LABELS = {
    "endpoint" => "PSC endpoints and PSC connection IDs",
    "project" => "projects",
    "network" => "VPC networks",
  }.freeze
  ENDPOINT_WITH_ID = %r{/forwardingRules/\d+\z}
  PSC_CONNECTION_ID = /\A\d{1,20}\z/

  PROJECT_ID = /(?:[a-z0-9][a-z0-9.-]*:)?[a-z][a-z0-9-]{4,28}[a-z0-9]/
  RESOURCE_NAME = /[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?/
  CONSUMER_PATTERNS = {
    "endpoint" => %r{\Aprojects/#{PROJECT_ID}/regions/#{RESOURCE_NAME}/forwardingRules/(?:\d{1,20}|#{RESOURCE_NAME})\z},
    "project" => /\A#{PROJECT_ID}\z/,
    "network" => %r{\Aprojects/#{PROJECT_ID}/global/networks/#{RESOURCE_NAME}\z},
  }.freeze

  DEFAULT_ALLOWED_PORTS = [5432, 6432].freeze

  # Stored when the row is made and never derived again.
  def self.initial_names(ubid)
    prefix = name_prefix_for(ubid)
    {
      health_check_name: "#{prefix}-hc",
      backend_service_name: "#{prefix}-bs",
      forwarding_rule_name: "#{prefix}-fr",
    }
  end

  # The forwarding rule takes every port, so this list is what keeps SSH
  # out of reach. A malformed flag falls back to the default; an empty
  # list exposes nothing.
  def self.allowed_ports(project)
    ports = project.get_ff_private_link_service_gcp_allowed_ports
    return DEFAULT_ALLOWED_PORTS unless ports.is_a?(Array) && ports.all? { it.is_a?(Integer) && it.between?(1, 65535) }

    ports.uniq.sort!
  end

  def exposed_ports
    private_link_service.ports.map(&:target_port) & self.class.allowed_ports(private_link_service.project)
  end

  def self.normalize(value)
    value.to_s.strip.delete_prefix(COMPUTE_URL_PREFIX)
  end

  def self.name_prefix_for(ubid)
    "psc-#{ubid[-20..]}"
  end

  def name_prefix
    self.class.name_prefix_for(ubid)
  end

  def credential
    private_link_service.location.location_credential_gcp
  end

  def gcp_project_id
    credential.project_id
  end

  def gcp_region
    private_link_service.location.name.delete_prefix("gcp-")
  end

  # Read from the stored URI once the attachment exists.
  def service_attachment_name
    service_attachment_uri&.split("/")&.last || "psc-#{ubid}"
  end

  # The service attachment's DNS domain, as GCP takes it. GCP adds the
  # record <endpoint name>.<domain> for each consumer endpoint.
  def domain_names
    domain = private_link_service.private_dns_domain
    domain ? ["#{domain}."] : []
  end

  # nil for a service without a private DNS name.
  def private_dns_state
    return unless private_link_service.private_dns_name

    service_attachment_uri ? "active" : "pending"
  end

  # [value, connection limit] of the approved rows that have a value.
  def accept_entries
    allowed_endpoints.select(&:matched?).map! { [it.value, it.connection_limit] }
  end

  def accept_values
    accept_entries.map!(&:first)
  end

  def fetch_service_attachment
    credential.service_attachments_client.get(project: gcp_project_id, region: gcp_region, service_attachment: service_attachment_name)
  rescue Google::Cloud::NotFoundError
    nil
  end

  def consumer_kind
    allowed_endpoints.first&.kind
  end

  def allowed_by(way)
    allowed_endpoints.select { it.way == way }
  end

  # Replaces the lists of the ways given, as {way => entries}; other lists
  # are left alone. Entries are [value, description] for psc_connection and
  # endpoint, [value, connection_limit, description] for project and
  # network. Makes no GCP call: respirate applies the result.
  def update_consumer_access(lists, keys: {})
    unless (unknown = lists.keys - CONSUMER_WAYS.keys).empty?
      fail Validation::ValidationFailed.new(keys[unknown.first] || "consumer_access" => "Consumers are accepted by: #{CONSUMER_WAYS.keys.join(", ")}")
    end

    replaced = allowed_endpoints.select { lists.key?(it.way) }
    rows = allowed_endpoints.group_by(&:way).transform_values! { |list| list.map! { it.values.slice(*CONSUMER_COLUMNS) } }
    # PSC connection IDs first: the endpoints are checked against them.
    (CONSUMER_WAYS.keys & lists.keys).each do |way|
      rows[way] = consumer_rows(way, lists[way], rows, keys[way] || "consumer_access")
    end
    kinds = rows.filter_map { |way, list| CONSUMER_WAYS[way] unless list.empty? }
    kinds.uniq!
    if kinds.size > 1
      added = (CONSUMER_WAYS.keys & lists.keys).find { !rows[it].empty? }
      has = (kinds - [CONSUMER_WAYS[added]]).map! { KIND_LABELS[it] }.join(" and ")
      fail Validation::ValidationFailed.new(keys[added] || "consumer_access" => "A service accepts consumers of one kind: PSC endpoints (by endpoint or PSC connection ID), projects or VPC networks. This one has #{has}, so #{KIND_LABELS[CONSUMER_WAYS[added]]} cannot be added; empty the other lists first, or in the same request")
    end
    if rows.sum { |_, list| list.size } > 5000
      fail Validation::ValidationFailed.new(keys[lists.keys.first] || "consumer_access" => "At most 5000 accepted entries")
    end

    DB.transaction do
      # The rows carry nothing worth archiving, so skip the destroy hooks.
      allowed_endpoints_dataset.where(id: replaced.map!(&:id)).delete(force: true)
      inserts = lists.keys.flat_map do |way|
        kind = CONSUMER_WAYS[way]
        rows[way].each_with_index.map { |row, position| [id, kind, position, *row.values_at(*CONSUMER_COLUMNS)] }
      end
      PrivateLinkServiceGcpAllowedEndpoint.import(
        [:private_link_service_gcp_resource_id, :kind, :position, *CONSUMER_COLUMNS],
        inserts,
      )
      associations.delete(:allowed_endpoints)
      private_link_service.incr_update_permissions
    end
  end

  def consumer_rows(way, entries, rows, key)
    kind = CONSUMER_WAYS.fetch(way)
    entries = entries.map { |value, *rest| [self.class.normalize(value), *rest] }
    entries.reject! { |value, *| value.empty? }
    descriptions = entries.map { it.last.to_s.strip }
    unless descriptions.all? { it.match?(Validation::AWS_VPC_ENDPOINT_DESCRIPTION) }
      fail Validation::ValidationFailed.new(key => "A description is one line of at most 255 printable characters")
    end

    inputs = entries.map(&:first)
    current = rows[way] || [].freeze
    made = case way
    when "psc_connection"
      unless (bad = inputs.grep_v(PSC_CONNECTION_ID)).empty?
        fail Validation::ValidationFailed.new(key => "A PSC connection ID is a number: #{bad.join(", ")}")
      end
      unless inputs.uniq.size == inputs.size
        fail Validation::ValidationFailed.new(key => "Each PSC connection can be listed once; repeated: #{inputs.tally.select { |_, n| n > 1 }.keys.join(", ")}")
      end
      known = current.to_h { [it[:psc_connection_id], it] }
      inputs.zip(descriptions).map! do |id, description|
        {
          psc_connection_id: id,
          value: known.dig(id, :value),
          connected: known.dig(id, :connected) || false,
          status: known.dig(id, :status),
          description:,
        }
      end
    when "endpoint"
      unless (by_id = inputs.grep(PSC_CONNECTION_ID)).empty?
        fail Validation::ValidationFailed.new(key => "#{by_id.join(", ")} is a PSC connection ID, not an endpoint; list it under PSC connection IDs or give the endpoint")
      end
      unless (by_name = inputs.grep(CONSUMER_PATTERNS["endpoint"]).grep_v(ENDPOINT_WITH_ID)).empty?
        fail Validation::ValidationFailed.new(key => "Give the endpoint by its ID, as projects/<project>/regions/<region>/forwardingRules/<endpoint ID> (its selfLinkWithId), not by its name: #{by_name.join(", ")}")
      end
      by_psc = rows["psc_connection"]&.select { inputs.include?(it[:value]) } || [].freeze
      unless by_psc.empty?
        fail Validation::ValidationFailed.new(key => "Already approved by PSC connection ID #{by_psc.map { it[:psc_connection_id] }.join(", ")}: #{by_psc.map { it[:value] }.join(", ")}")
      end
      known = current.to_h { [it[:value], it] }
      inputs.zip(descriptions).map! do |value, description|
        {
          value:,
          connected: known.dig(value, :connected) || false,
          status: known.dig(value, :status),
          description:,
        }
      end
    else
      known = current.to_h { [it[:value], it] }
      entries.zip(descriptions).map! do |(value, limit, _), description|
        {
          value:,
          connection_limit: limit.to_s.strip.empty? ? DEFAULT_CONNECTION_LIMIT : Integer(limit.to_s, 10, exception: false) || 0,
          connected: known.dig(value, :connected) || false,
          status: known.dig(value, :status),
          description:,
        }
      end
    end

    values = made.filter_map { it[:value] }
    unless values.uniq.size == values.size
      fail Validation::ValidationFailed.new(key => "Each #{CONSUMER_LABELS[kind]} can be listed once; repeated: #{values.tally.select { |_, n| n > 1 }.keys.join(", ")}")
    end
    bad = values.grep_v(CONSUMER_PATTERNS.fetch(kind))
    fail Validation::ValidationFailed.new(key => "Not a valid #{CONSUMER_LABELS[kind]}: #{bad.join(", ")}") unless bad.empty?
    unless kind == "endpoint" || made.all? { it[:connection_limit].between?(1, 1000) }
      fail Validation::ValidationFailed.new(key => "Connection limit must be between 1 and 1000")
    end
    made
  end

  # Joins the attachment's connected endpoints to the approved rows and
  # returns the endpoints GCP should accept, as sorted ID paths. A row
  # that matches no connection is skipped; a connection that matches no
  # row is left out, so GCP keeps it pending. Accepted connections are
  # matched first, so a new one never pushes an old one out of a limit.
  # What the join finds is set on the rows and not saved: the rows that
  # changed are returned as well, for the caller to save.
  def reconcile_accept_list(connected_endpoints)
    connections = connected_endpoints.map do
      endpoint = self.class.normalize(it.endpoint_with_id.empty? ? it.endpoint : it.endpoint_with_id)
      {
        psc_connection_id: it.psc_connection_id.to_s,
        endpoint:,
        status: it.status.to_s,
        project: endpoint[%r{\Aprojects/([^/]+)/}, 1],
        network: self.class.normalize(it.consumer_network),
      }
    end
    connections.sort_by! { [(it[:status] == "ACCEPTED") ? 0 : 1, it[:psc_connection_id]] }
    taken = allowed_endpoints.filter_map(&:value)
    accepted = []
    allowed_endpoints.each do |row|
      matches = case row.kind
      when "endpoint"
        connections.select { row.matched? ? it[:endpoint] == row.value : it[:psc_connection_id] == row.psc_connection_id }.first(1)
      when "project" then connections.select { it[:project] == row.value }.first(row.connection_limit)
      else connections.select { it[:network] == row.value }.first(row.connection_limit)
      end
      status = if row.kind == "endpoint"
        matches.first&.fetch(:status)
      elsif !matches.empty?
        "#{matches.size} accepted"
      end
      changes = {connected: !matches.empty?, status:}
      # An endpoint another row holds stays that row's: the ID is shown
      # connected, without an endpoint of its own.
      if !row.matched? && (found = matches.first) && !taken.include?(found[:endpoint])
        changes[:value] = found[:endpoint]
        taken << found[:endpoint]
      end
      row.set(changes)
      accepted.concat(matches.map! { it[:endpoint] })
    end
    accepted.uniq!
    [accepted.sort!, allowed_endpoints.select(&:modified?)]
  end

  def approved_endpoints
    allowed_by("endpoint").map! do
      {
        endpoint: it.value,
        connected: it.connected,
        status: it.status,
        description: it.description,
      }
    end
  end

  def approved_psc_connections
    allowed_by("psc_connection").map! do
      {
        psc_connection_id: it.psc_connection_id,
        state: it.matched? ? "matched" : "unmatched",
        endpoint: it.value,
        connected: it.connected,
        status: it.status,
        description: it.description,
      }
    end
  end

  def approved_projects
    allowed_by("project").map! do
      {
        project: it.value,
        connection_limit: it.connection_limit,
        connected: it.connected,
        status: it.status,
        description: it.description,
      }
    end
  end

  def approved_networks
    allowed_by("network").map! do
      {
        network: it.value,
        connection_limit: it.connection_limit,
        connected: it.connected,
        status: it.status,
        description: it.description,
      }
    end
  end
end

# Table: private_link_service_gcp_resource
# Columns:
#  id                     | uuid    | PRIMARY KEY
#  gcp_vpc_id             | uuid    | NOT NULL
#  firewall_priority      | integer |
#  forwarding_rule_ip     | inet    |
#  service_attachment_uri | text    |
#  health_check_name      | text    | NOT NULL
#  backend_service_name   | text    | NOT NULL
#  forwarding_rule_name   | text    | NOT NULL
#  private_dns_error      | text    |
# Indexes:
#  private_link_service_gcp_resource_pkey                          | PRIMARY KEY btree (id)
#  private_link_service_gcp_resou_gcp_vpc_id_firewall_priority_key | UNIQUE btree (gcp_vpc_id, firewall_priority)
# Check constraints:
#  pls_gcp_firewall_priority_range | ((firewall_priority % 2) = 0 AND firewall_priority >= 9000 AND firewall_priority <= 9998)
# Foreign key constraints:
#  private_link_service_gcp_resource_gcp_vpc_id_fkey | (gcp_vpc_id) REFERENCES gcp_vpc(id)
#  private_link_service_gcp_resource_id_fkey         | (id) REFERENCES private_link_service(id) ON DELETE CASCADE
# Referenced By:
#  private_link_service_gcp_allowed_endpoint | private_link_service_gcp_allo_private_link_service_gcp_res_fkey | (private_link_service_gcp_resource_id) REFERENCES private_link_service_gcp_resource(id) ON DELETE CASCADE
#  private_link_service_gcp_nat_subnet       | private_link_service_gcp_nat__private_link_service_gcp_res_fkey | (private_link_service_gcp_resource_id) REFERENCES private_link_service_gcp_resource(id) ON DELETE CASCADE

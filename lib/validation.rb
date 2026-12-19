# frozen_string_literal: true

require "time"
require "netaddr"
require "excon"
require "aws-sdk-core"

module Validation
  class ValidationFailed < CloverError
    def initialize(details)
      super(400, "InvalidRequest", "Validation failed for following fields: #{details.keys.join(", ")}", details)
    end
  end

  module PublicKeyValidation
    ssh_public_key_line = /(([^# \r\n]|"[^"\r\n]+")+ +)? *[^# \r\n]+ +[A-Za-z0-9+\/]+=*( +[^\r\n]*)?/
    VALID_SSH_PUBLIC_KEY_LINE = /^#{ssh_public_key_line}\r?$/
    VALID_SSH_AUTHORIZED_KEYS = /\A(([ \t]*|(#[^\r\n]*)?|#{ssh_public_key_line})(\r?\n|\z))+\z/

    def validate
      super
      if validate_ssh_public_key?
        validates_format(VALID_SSH_AUTHORIZED_KEYS, :public_key, message: "invalid SSH public key format")
        unless errors.on(:public_key)
          validates_format(VALID_SSH_PUBLIC_KEY_LINE, :public_key, message: "must contain at least one valid SSH public key")
        end
      end
    end

    def validate_ssh_public_key?
      new?
    end
  end

  # Allow DNS compatible names
  # - Max length 63
  # - Only lowercase letters, numbers, and hyphens
  # - Not start or end with a hyphen
  # Adapted from https://stackoverflow.com/a/7933253
  # Do not allow uppercase letters to not deal with case sensitivity
  ALLOWED_NAME_PATTERN = %r{\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z}

  # Different operating systems have different conventions.
  # Below are reasonable restrictions that works for most (all?) systems.
  # - Max length 32
  # - Only lowercase letters, numbers, hyphens and underscore
  # - Not start with a hyphen or number
  ALLOWED_OS_USER_NAME_PATTERN = %r{\A[a-z_][a-z0-9_-]{0,31}\z}

  # Minio user name, we are using ALLOWED_OS_USER_NAME_PATTERN with min length of 3
  ALLOWED_MINIO_USERNAME_PATTERN = %r{\A[a-z_][a-z0-9_-]{2,31}\z}

  # Victoriametrics user name, we are using ALLOWED_OS_USER_NAME_PATTERN with min length of 3
  ALLOWED_VICTORIA_METRICS_USERNAME_PATTERN = %r{\A[a-z_][a-z0-9_-]{2,31}\z}

  ALLOWED_PORT_RANGE_PATTERN = %r{\A(\d+)(?:\.\.(\d+))?\z}

  # - Max length 63
  # - Alphanumeric, hyphen, underscore, space, parantheses, exclamation, question mark, star
  ALLOWED_SHORT_TEXT_PATTERN = %r{\A[a-zA-Z0-9_\-!?*() ]{1,63}\z}

  # - Max length 63
  # - Unicode letters, numbers, hyphen, space
  ALLOWED_ACCOUNT_NAME = %r{\A\p{L}[\p{L}0-9\- ]{1,62}\z}

  # Allow Kubernetes Names
  # - Same with regular name pattern, but shorter (40 chars)
  ALLOWED_KUBERNETES_NAME_PATTERN = %r{\A[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?\z}

  # Machine image version labels (e.g. v1.0, 20260423120000)
  # - Max length 64
  # - ASCII letters, numbers, dot, hyphen, underscore
  # - Must start with a letter or number
  ALLOWED_MACHINE_IMAGE_VERSION_LABEL_PATTERN = %r{\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z}

  AWS_ACCOUNT_ID_PATTERN = %r{\A\d{12}\z}
  AWS_VPC_ID_PATTERN = %r{\Avpc-(?:[0-9a-f]{8}|[0-9a-f]{17})\z}
  GCP_PROJECT_ID_PATTERN = %r{\A[a-z][a-z0-9-]{4,28}[a-z0-9]\z}
  GCP_NETWORK_NAME_PATTERN = %r{\A[a-z](?:[-a-z0-9]{0,61}[a-z0-9])?\z}
  GCP_NETWORK_PATH_PATTERN = %r{\Aprojects/([^/]+)/global/networks/([^/]+)\z}

  def self.validate_name(name)
    msg = "Name must only contain lowercase letters, numbers, and hyphens and have max length 63."
    fail ValidationFailed.new({name: msg}) unless name&.match?(ALLOWED_NAME_PATTERN)
  end

  MAX_POSTGRES_CLIENT_CERT_DURATION = 60 * 60 * 24 * 366

  def self.validate_postgres_cert_auth_user_name(name)
    unless name&.match?(/\A[a-zA-Z0-9_-]{1,64}\z/)
      fail ValidationFailed.new({name: "Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters."})
    end
    if ["postgres", "ubi_replication", "all"].include?(name)
      fail ValidationFailed.new({name: "Name must not be postgres, ubi_replication, or all."})
    end
  end

  def self.validate_minio_username(username)
    msg = "Minio user must only contain lowercase letters, numbers, hyphens and underscore and cannot start with a number or hyphen. It also have max length of 32, min length of 3."
    fail ValidationFailed.new({username: msg}) unless username&.match?(ALLOWED_MINIO_USERNAME_PATTERN)
  end

  def self.validate_minio_setup(storage_size_gib:, pool_count:, server_count:, drive_count:)
    per_pool_server_count = server_count / pool_count
    per_pool_drive_count = drive_count / pool_count
    per_pool_storage_size = storage_size_gib / pool_count
    fail ValidationFailed.new({server_count: "Minio per pool server count < 1"}) if per_pool_server_count < 1
    fail ValidationFailed.new({drive_count: "Minio per pool drive count < 1"}) if per_pool_drive_count < 1
    fail ValidationFailed.new({storage_size_gib: "Minio per pool storage size < 1"}) if per_pool_storage_size < 1

    [per_pool_server_count, per_pool_drive_count, per_pool_storage_size]
  end

  def self.validate_vm_size(size, arch, only_visible: false)
    available_vm_sizes = Option::VmSizes.select { !only_visible || it.visible }
    unless (vm_size = available_vm_sizes.find { it.name == size && it.arch == arch })
      fail ValidationFailed.new({size: "\"#{size}\" is not a valid virtual machine size. Available sizes: #{available_vm_sizes.map(&:name)}"})
    end

    vm_size
  end

  def self.validate_vm_storage_size(size, arch, storage_size)
    storage_size = storage_size.to_i
    vm_size = validate_vm_size(size, arch)
    fail ValidationFailed.new({storage_size: "Storage size must be one of the following: #{vm_size.storage_size_options.join(", ")}"}) unless vm_size.storage_size_options.include?(storage_size)

    storage_size
  end

  def self.validate_vm_gpu(gpu, location, project, vm_size, require_gpu_size: false)
    if (match = gpu.match(/^(\d+):(.*)$/))
      gpu_count, gpu_device = match[1].to_i, match[2]
    else
      fail ValidationFailed.new({gpu: "gpu field must be in the format 'count:device_name'."})
    end
    valid_gpu_count = [0, 1, 2, 4, 8]
    fail ValidationFailed.new({gpu: "gpu count must be one of the following: #{valid_gpu_count.join(", ")}"}) unless valid_gpu_count.include?(gpu_count)

    return [0, nil] if gpu_count == 0

    fail ValidationFailed.new({gpu: "gpu not available for burstable vms"}) if vm_size&.family == "burstable"
    fail ValidationFailed.new({gpu: "gpu not available for this project"}) unless project.get_ff_gpu_vm
    fail ValidationFailed.new({gpu: "gpu type must be specified when gpu count is greater than 0."}) if gpu_device.nil? || gpu_device.empty?
    fail ValidationFailed.new({gpu: "gpu type unsupported"}) unless !!BillingRate.from_resource_properties("Gpu", gpu_device, location)
    gpu_sizes = Option::VmSizes.select { it.gpu_device == gpu_device }.map(&:name)
    if require_gpu_size && !gpu_sizes.empty? && vm_size&.gpu_device != gpu_device
      fail ValidationFailed.new({size: "#{PciDevice.device_name(gpu_device)} GPUs are only available with the sizes #{gpu_sizes.join(", ")}"})
    end

    [gpu_count, gpu_device]
  end

  def self.validate_boot_image(image_name)
    unless Option::BootImages.find { it.name == image_name } || image_name.include?("@")
      fail ValidationFailed.new({boot_image: "\"#{image_name}\" is not a valid boot image name. Available boot image names are: #{Option::BootImages.map(&:name)}, or you can use machine-image-name@version, machine-image-name@latest"})
    end
  end

  def self.validate_load_balancer_stack(stack)
    unless [LoadBalancer::Stack::IPV4, LoadBalancer::Stack::IPV6, LoadBalancer::Stack::DUAL].include?(stack)
      fail ValidationFailed.new({stack: "\"#{stack}\" is not a valid load balancer stack option. Available options: #{LoadBalancer::Stack::IPV4}, #{LoadBalancer::Stack::IPV6}, #{LoadBalancer::Stack::DUAL}"})
    end

    stack
  end

  def self.validate_load_balancer_health_check_endpoint(endpoint)
    URI.parse("https://").path = endpoint
  rescue URI::Error
    fail ValidationFailed.new({health_check_endpoint: "Health check endpoint must be a valid URL path starting with /"})
  end

  def self.validate_os_user_name(os_user_name)
    msg = "OS user name must only contain lowercase letters, numbers, hyphens and underscore and cannot start with a number or hyphen. It also have max length of 32."
    fail ValidationFailed.new({user: msg}) unless os_user_name&.match?(ALLOWED_OS_USER_NAME_PATTERN)
  end

  def self.validate_storage_volumes(storage_volumes, boot_disk_index)
    allowed_keys = [
      :encrypted, :size_gib, :boot, :read_only, :image,
      :max_read_mbytes_per_sec, :max_write_mbytes_per_sec,
      :vring_workers, :track_written, :machine_image_version_id,
      :remote_storage_server_id,
    ]
    fail ValidationFailed.new({storage_volumes: "At least one storage volume is required."}) if storage_volumes.empty?
    if boot_disk_index < 0 || boot_disk_index >= storage_volumes.length
      fail ValidationFailed.new({boot_disk_index: "Boot disk index must be between 0 and #{storage_volumes.length - 1}"})
    end

    storage_volumes.each { |volume|
      volume.each_key { |key|
        fail ValidationFailed.new({storage_volumes: "Invalid key: #{key}"}) unless allowed_keys.include?(key)
      }
      if !volume.fetch(:encrypted, true) && !volume.fetch(:read_only, false)
        fail ValidationFailed.new({storage_volumes: "Unencrypted non-read-only volumes are not allowed."})
      end
    }
  end

  def self.validate_provider_location_name(provider, location_name)
    unless provider == "aws" && Option::AWS_LOCATIONS.include?(location_name)
      msg = "AWS location name must be one of the following: #{Option::AWS_LOCATIONS.join(", ")}"
      fail ValidationFailed.new({name: msg})
    end
  end

  def self.validate_date(date, param = "date")
    Time.parse(date.to_s, zone: "UTC")
  rescue ArgumentError
    msg = "\"#{date}\" is not a valid date for \"#{param}\"."
    fail ValidationFailed.new({param => msg})
  end

  def self.validate_postgres_superuser_password(original_password, repeat_password = nil)
    messages = []
    messages.push("Password must have 12 characters minimum.") if original_password.size < 12
    messages.push("Password must have at least one lowercase letter.") unless original_password.match?(/[a-z]/)
    messages.push("Password must have at least one uppercase letter.") unless original_password.match?(/[A-Z]/)
    messages.push("Password must have at least one digit.") unless original_password.match?(/[0-9]/)

    repeat_message = "Passwords must match." if repeat_password && original_password != repeat_password

    details = {}
    details["password"] = messages unless messages.empty?
    details["repeat_password"] = repeat_message if repeat_message
    fail ValidationFailed.new(details) unless details.empty?
  end

  def self.validate_cidr(cidr)
    if cidr.include?(".")
      NetAddr::IPv4Net.parse(cidr)
    elsif cidr.include?(":")
      NetAddr::IPv6Net.parse(cidr)
    else
      fail ValidationFailed.new({cidr: "Invalid CIDR"})
    end
  rescue NetAddr::ValidationError
    fail ValidationFailed.new({cidr: "Invalid CIDR"})
  end

  IPV4_CIDR_PATTERN = %r{\A\d{1,3}(?:\.\d{1,3}){3}/\d{1,2}\z}

  def self.validate_private_subnet_ipv4_range(range, project:, location:, key:)
    max_prefix = location.aws? ? 24 : 26
    range = range.strip
    net = begin
      NetAddr::IPv4Net.parse(range) if range.match?(IPV4_CIDR_PATTERN)
    rescue NetAddr::ValidationError
      nil
    end

    prefix = net.netmask.prefix_len if net
    message = if net.nil?
      "Enter an address and a size, such as 10.20.0.0/20."
    elsif PrivateSubnet::PRIVATE_IPV4_NETS.none? { [0, 1].include?(it.rel(net)) }
      "#{range} isn't a private range. Use one inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16."
    elsif prefix > max_prefix
      "/#{prefix} is too small#{" for an AWS location" if location.aws?}. Use /16 to /#{max_prefix}."
    elsif prefix < 16
      "/#{prefix} is too large. Use /16 to /#{max_prefix}."
    elsif net.to_s != range
      "A /#{prefix} can't start at #{range.split("/").first}. Use #{net}."
    end
    fail ValidationFailed.new({key => message}) if message

    unless project.private_subnets_dataset.where(location_id: location.id).overlapping_net4(net).empty?
      fail ValidationFailed.new({key => "#{net} overlaps another private subnet of the project in this location."})
    end

    net.to_s
  end

  # "*" or the IAM ARN of an account root, user or role, as a VPC endpoint
  # service accepts.
  AWS_PRINCIPAL_RESOURCE = %r{\A(root|(user|role)/[\w+=,.@/-]+)\z}

  def self.validate_aws_principals(principals)
    invalid = principals.reject { aws_principal?(it) }
    return if invalid.empty?

    fail ValidationFailed.new({"allowed_principals" => "Each principal must be \"*\" or an IAM ARN of an account root, user or role, like arn:aws:iam::123456789012:root or arn:aws:iam::123456789012:role/name; invalid: #{invalid.join(", ")}"})
  end

  # An AWS resource id is its type prefix and 17 hexadecimal characters; the
  # EC2 API model carries no pattern for it.
  AWS_VPC_ENDPOINT_ID = /\Avpce-[0-9a-f]{17}\z/
  AWS_VPC_ENDPOINT_DESCRIPTION = /\A[[:print:]]{0,255}\z/

  def self.validate_aws_vpc_endpoints(entries)
    ids = entries.map(&:first)
    invalid = ids.grep_v(AWS_VPC_ENDPOINT_ID)
    unless invalid.empty?
      fail ValidationFailed.new({"allowed_vpc_endpoints" => "Each entry needs a VPC endpoint id like vpce-0123456789abcdef0; invalid: #{invalid.join(", ")}"})
    end
    unless ids.uniq.length == ids.length
      fail ValidationFailed.new({"allowed_vpc_endpoints" => "Each VPC endpoint can be listed once; repeated: #{ids.tally.select { |_, n| n > 1 }.keys.join(", ")}"})
    end
    unless entries.all? { |_, description| description.match?(AWS_VPC_ENDPOINT_DESCRIPTION) }
      fail ValidationFailed.new({"allowed_vpc_endpoints" => "A description is one line of at most 255 printable characters"})
    end
  end

  def self.aws_principal?(principal)
    return true if principal == "*"
    return false unless Aws::ARNParser.arn?(principal)

    arn = Aws::ARNParser.parse(principal)
    Aws::Partitions.partitions.any? { it.name == arn.partition } &&
      arn.service == "iam" &&
      arn.region.empty? &&
      arn.account_id.match?(/\A\d{12}\z/) &&
      arn.resource.match?(AWS_PRINCIPAL_RESOURCE)
  rescue Aws::Errors::InvalidARNError
    false
  end

  ALLOWED_PROTOCOLS = %w[tcp udp].freeze

  def self.validate_protocol(protocol)
    return "tcp" if protocol.nil?
    protocol = protocol.downcase
    fail ValidationFailed.new({protocol: "Invalid protocol, must be tcp or udp"}) unless ALLOWED_PROTOCOLS.include?(protocol)
    protocol
  end

  def self.validate_port_range(port_range)
    return [0, 65535] if port_range.nil?

    fail ValidationFailed.new({port_range: "Invalid port range"}) unless (match = port_range.match(ALLOWED_PORT_RANGE_PATTERN))

    start_port = match[1].to_i

    if match[2]
      end_port = match[2].to_i
      fail ValidationFailed.new({port_range: "Start port must be between 0 to 65535"}) unless (0..65535).cover?(start_port)
      fail ValidationFailed.new({port_range: "End port must be between 0 to 65535"}) unless (0..65535).cover?(end_port)
      fail ValidationFailed.new({port_range: "Start port must be smaller than or equal to end port"}) unless start_port <= end_port
    else
      fail ValidationFailed.new({port_range: "Port must be between 0 to 65535"}) unless (0..65535).cover?(start_port)
    end

    end_port ? [start_port, end_port] : [start_port]
  end

  def self.validate_port(port_name, port)
    fail ValidationFailed.new({port_name => "Port must be an integer"}) unless port.to_i.to_s == port.to_s
    fail ValidationFailed.new({port_name => "Port must be between 0 to 65535"}) unless (0..65535).cover?(port.to_i)

    port.to_i
  end

  def self.validate_load_balancer_ports(ports)
    seen_ports = Set.new

    ports.each do |src_port, dst_port|
      validate_port(:src_port, src_port)
      validate_port(:dst_port, dst_port)

      [src_port, dst_port].uniq.each do |port|
        if seen_ports.include?(port)
          fail ValidationFailed.new({port: "Port conflict detected: #{port} is already in use"})
        end

        seen_ports << port
      end
    end
  end

  def self.validate_short_text(text, field_name)
    fail ValidationFailed.new({field_name: "The #{field_name} must have max length 63 and only contain alphanumeric characters, hyphen, underscore, space, parantheses, exclamation, question mark and star."}) unless text.match?(ALLOWED_SHORT_TEXT_PATTERN)
  end

  def self.validate_account_name(name)
    fail ValidationFailed.new({name: "Name must only contain letters, numbers, spaces, and hyphens and have max length 63."}) unless name&.match?(ALLOWED_ACCOUNT_NAME)
  end

  def self.validate_url(url)
    uri = URI.parse(url)
    fail ValidationFailed.new({url: "Invalid URL scheme. Only https URLs are supported."}) if uri.scheme != "https"
    fail ValidationFailed.new({url: "Invalid URL"}) if uri.host.nil? || uri.host.empty?
  rescue URI::InvalidURIError
    fail ValidationFailed.new({url: "Invalid URL"})
  end

  def self.validate_log_destination_options(type, options)
    return unless options

    allowed_key = (type == "otlp") ? "headers" : "structured_data"
    extra = options.keys - [allowed_key]
    fail ValidationFailed.new({options: "options may only contain '#{allowed_key}' for #{type}"}) if extra.any?

    if type == "otlp"
      headers = options["headers"]
      if headers
        fail ValidationFailed.new({options: "options.headers must be a flat object with string values"}) unless
          headers.is_a?(Hash) && headers.values.all?(String)
      end
    else
      sd = options["structured_data"]
      if sd
        fail ValidationFailed.new({options: "options.structured_data must be an object mapping SD-IDs to key/value objects"}) unless
          sd.is_a?(Hash) && sd.values.all? { it.is_a?(Hash) && it.values.all?(String) }
      end
    end
  end

  # Headers a remote_write client may not set, from reservedHeaders and
  # validateHeaders in prometheus/config/config.go.
  PROMETHEUS_RESERVED_HEADERS = %w[accept-encoding authorization connection
    content-encoding content-length content-type host keep-alive
    proxy-authenticate proxy-authorization user-agent www-authenticate
    x-amz-content-sha256 x-amz-date x-amz-security-token
    x-prometheus-remote-read-version x-prometheus-remote-write-version].freeze

  def self.validate_metric_destination_auth(username, password, options)
    fail ValidationFailed.new({username: "must be set together with password"}) if username.nil? != password.nil?

    if options
      extra = options.keys - %w[authorization headers]
      fail ValidationFailed.new({options: "options may only contain 'authorization' and 'headers'"}) if extra.any?

      if options.key?("authorization")
        authorization = options["authorization"]
        fail ValidationFailed.new({options: "options.authorization must be an object with a non-empty string 'credentials' and an optional string 'type'"}) unless
          authorization.is_a?(Hash) && (authorization.keys - %w[type credentials]).empty? &&
            authorization["credentials"].is_a?(String) && !authorization["credentials"].empty?

        # Prometheus trims the type and defaults it to Bearer when empty.
        type = authorization.fetch("type", "Bearer")
        fail ValidationFailed.new({options: "options.authorization.type must be a non-empty string"}) unless type.is_a?(String) && !type.strip.empty?
        fail ValidationFailed.new({options: "options.authorization.type cannot be basic, set username and password instead"}) if type.strip.casecmp?("basic")
        fail ValidationFailed.new({options: "options.authorization cannot be combined with username and password"}) if username
      end

      if options.key?("headers")
        headers = options["headers"]
        fail ValidationFailed.new({options: "options.headers must be a flat object with string values"}) unless
          headers.is_a?(Hash) && headers.values.all?(String)
        reserved = headers.keys.select { PROMETHEUS_RESERVED_HEADERS.include?(it.downcase) }
        fail ValidationFailed.new({options: "options.headers cannot set #{reserved.join(", ")}"}) if reserved.any?
      end
    end

    unless username || options&.key?("authorization") || options&.dig("headers")&.any?
      fail ValidationFailed.new({options: "no credentials given, set username and password, options.authorization, or options.headers"})
    end
  end

  def self.validate_aws_vpc_peering(peer_account_id:, peer_vpc_id:, peer_region:, region:)
    details = {}
    details["peer_account_id"] = "AWS account ID must be 12 digits, such as 123456789012. It is in the account menu at the top right of the AWS console." unless peer_account_id.match?(AWS_ACCOUNT_ID_PATTERN)
    details["peer_vpc_id"] = "VPC ID must look like vpc-0123456789abcdef0. It is under Your VPCs in the AWS VPC console." unless peer_vpc_id.match?(AWS_VPC_ID_PATTERN)
    details["aws.peer_region"] = "Cross-region VPC peering is not supported yet. The VPC must be in #{region}, the region of this private subnet." unless peer_region == region
    fail ValidationFailed.new(details) unless details.empty?
  end

  def self.validate_gcp_vpc_peering(peer_account_id:, peer_vpc_id:)
    details = {}
    network = peer_vpc_id.delete_prefix("https://www.googleapis.com/compute/v1/")
    if (m = GCP_NETWORK_PATH_PATTERN.match(network))
      path_project, network = m.captures
      details["peer_vpc_id"] = "The network path names project #{path_project}, not #{peer_account_id}." unless path_project == peer_account_id
    end
    details["peer_account_id"] = "GCP project ID must be 6 to 30 lowercase letters, digits or hyphens, start with a letter and not end with a hyphen, such as my-project-123. Use the project ID, not the project number." unless peer_account_id.match?(GCP_PROJECT_ID_PATTERN)
    details["peer_vpc_id"] ||= "VPC network name must be 1 to 63 lowercase letters, digits or hyphens, start with a letter and not end with a hyphen." unless network.match?(GCP_NETWORK_NAME_PATTERN)
    fail ValidationFailed.new(details) unless details.empty?
    "projects/#{peer_account_id}/global/networks/#{network}"
  end

  def self.validate_syslog_url(url)
    uri = URI.parse(url)
    fail ValidationFailed.new({url: "Invalid URL scheme. Only tcp URLs are supported for syslog."}) if uri.scheme != "tcp"
    fail ValidationFailed.new({url: "Invalid URL"}) if uri.host.nil? || uri.host.empty?
    fail ValidationFailed.new({url: "Invalid URL"}) if uri.port.nil?
    fail ValidationFailed.new({url: "port must be between 1 and 65535"}) unless (1..65535).cover?(uri.port)
  rescue URI::InvalidURIError
    fail ValidationFailed.new({url: "Invalid URL"})
  end

  def self.validate_vcpu_quota(project, resource_type, requested_vcpu_count, name: :size)
    if !project.quota_available?(resource_type, requested_vcpu_count)
      current_used_vcpu_count = project.current_resource_usage(resource_type)
      effective_quota_value = project.effective_quota_value(resource_type)

      fail ValidationFailed.new({name => "Insufficient quota for requested size. Requested vCPU count: #{requested_vcpu_count}, currently used vCPU count: #{current_used_vcpu_count}, maximum allowed vCPU count: #{effective_quota_value}, remaining vCPU count: #{effective_quota_value - current_used_vcpu_count}"})
    end
  end

  def self.validate_billing_rate(resource_type, resource_family, location)
    unless BillingRate.from_resource_properties(resource_type, resource_family, location)
      fail ValidationFailed.new({location: "Resource family #{resource_family} is not available in location #{Location[name: location].display_name}"})
    end
  end

  def self.validate_cloudflare_turnstile(cf_response)
    return unless Config.cloudflare_turnstile_site_key

    response = Excon.post("https://challenges.cloudflare.com/turnstile/v0/siteverify",
      headers: {"Content-Type" => "application/x-www-form-urlencoded"},
      body: URI.encode_www_form(secret: Config.cloudflare_turnstile_secret_key, response: cf_response),
      expects: 200)
    response_hash = JSON.parse(response.body)
    unless response_hash["success"]
      Clog.emit("cloudflare turnstile validation failed", {cf_validation_failed: response_hash["error-codes"]})
      fail ValidationFailed.new({cloudflare_turnstile: "Validation failed. Please try again."})
    end
  end

  def self.validate_kubernetes_name(name)
    fail ValidationFailed.new({name: "Kubernetes cluster name must only contain lowercase letters, numbers, and hyphens and have max length 40."}) unless name&.match?(ALLOWED_KUBERNETES_NAME_PATTERN)
  end

  def self.validate_kubernetes_cp_node_count(count)
    fail ValidationFailed.new({control_plane_node_count: "Kubernetes cluster control plane can have either 1 or 3 nodes"}) unless [1, 3].include?(count)
  end

  def self.validate_kubernetes_worker_node_count(count)
    fail ValidationFailed.new({worker_node_count: "Kubernetes worker node count is not a valid integer."}) unless count.is_a?(Integer)
    fail ValidationFailed.new({worker_node_count: "Kubernetes worker node count must be greater than 0."}) if count <= 0
  end

  def self.validate_kubernetes_version(version)
    fail ValidationFailed.new({version: "Kubernetes version \"#{version}\" is not supported. Available versions: #{Option.selectable_kubernetes_versions.join(", ")}"}) unless Option.selectable_kubernetes_versions.include?(version)
  end

  def self.validate_kubernetes_location(location_id)
    return if Option.kubernetes_locations.any? { it.id == location_id }
    fail ValidationFailed.new({location: "Kubernetes clusters are not supported in this location. Available locations: #{Option.kubernetes_locations.map(&:display_name).join(", ")}"})
  end

  def self.validate_victoria_metrics_username(username)
    msg = "VictoriaMetrics user must only contain lowercase letters, numbers, hyphens and underscore and cannot start with a number or hyphen. It also has a max length of 32 and a min length of 3."
    fail ValidationFailed.new({username: msg}) unless username&.match?(ALLOWED_VICTORIA_METRICS_USERNAME_PATTERN)
  end

  def self.validate_victoria_metrics_storage_size(storage_size)
    min_storage_size, max_storage_size = 1, 4000
    storage_size = storage_size.to_i

    fail ValidationFailed.new({storage_size: "VictoriaMetrics storage must be between #{min_storage_size}GiB and #{max_storage_size}GiB"}) unless storage_size.between?(min_storage_size, max_storage_size)

    storage_size
  end

  def self.validate_rfc3339_datetime_str(datetime_str, param = "time")
    # Try parsing as RFC 3339 datetime string
    Time.rfc3339(datetime_str).utc
  rescue ArgumentError
    msg = "\"#{datetime_str}\" is not a valid date for \"#{param}\"."
    fail ValidationFailed.new({param => msg})
  end

  def self.validate_from_option_tree(option_tree, option_parents, params)
    params.sort_by { |k, _| option_parents[k].count }.each do |key, value|
      parents = option_parents[key]
      subtree = option_tree

      parents.each do |parent|
        parent_value = params[parent]
        subtree = subtree[parent][parent_value]
      end

      if subtree[key][value].nil?
        display_key = key.tr("_", " ")
        available_options = subtree[key].keys.map! { it.is_a?(Location) ? it.display_name : it.to_s }.join(", ")
        fail ValidationFailed.new({key.to_sym => "Invalid #{display_key}. Available options: #{available_options}"})
      end
    end
  end

  def self.validate_postgres_upgrade(postgres_resource, target_version)
    fail ValidationFailed.new({needs_convergence: "Database cluster is waiting for convergence, please wait for it to complete"}) if postgres_resource.needs_convergence?
    fail ValidationFailed.new({read_replica: "Read replicas cannot be upgraded"}) if postgres_resource.read_replica?
    fail ValidationFailed.new({version: "Database is already at the latest version"}) unless postgres_resource.can_upgrade?
    targets = postgres_resource.upgrade_target_versions
    fail ValidationFailed.new({target_version: "Cannot upgrade to version #{target_version}. Available versions: #{targets.join(", ")}"}) unless targets.include?(target_version)
  end

  def self.validate_postgres_version(version)
    fail ValidationFailed.new({version: "Version #{version} is not supported"}) unless Option::POSTGRES_VERSION_OPTIONS.include?(version)
  end

  # Hugepages come out of VM memory, so the ceiling is lower on small servers,
  # where 75% would not leave enough behind for backends and the rest of the
  # system.
  def self.postgres_max_shared_memory_percent(memory_gib)
    (memory_gib <= 16) ? 50 : 75
  end

  def self.validate_postgres_restart_sensitive_params(version, user_config, parent: nil, children: [].freeze)
    params = PostgresServer.restart_sensitive_params
    target_values = lambda do |cfg_version, cfg|
      validator = PostgresConfigValidator.new(cfg_version)
      params.to_h { |k| [k, Integer(cfg[k] || validator.default(k))] }
    end

    target = target_values.call(version, user_config)
    errors = {}

    if parent
      parent_target = target_values.call(parent.version, parent.user_config)
      params.each do |k|
        errors[k] = "must be >= #{parent_target[k]} to match the primary's current value" if target[k] < parent_target[k]
      end
    end

    children.each do |child|
      child_target = target_values.call(child.version, child.user_config)
      params.each do |k|
        errors[k] ||= "must be <= #{child_target[k]} to match read replica '#{child.name}''s current value" if target[k] > child_target[k]
      end
    end

    fail ValidationFailed.new(errors.transform_keys { |key| "pg_config.#{key}" }) if errors.any?
  end
end

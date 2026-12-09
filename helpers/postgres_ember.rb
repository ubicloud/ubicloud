# frozen_string_literal: true

# Shared by the project-scoped, anonymous and internal ember routes.
#
# These live here rather than beside one of those route files because route
# files are autoloaded per hash branch: a method defined in the project branch
# does not exist until somebody has hit a project URL.
class Clover
  # The options the create form offers: what the project can actually use, so
  # a location it cannot see is not on the list.
  def postgres_ember_create_options
    @locations = Location.for_project(@project.id).all
    @pg_versions = EmberTemplate.where(state: "ready", workload: "postgres").distinct.select_map(:version).sort
  end

  def postgres_ember_create
    location = postgres_ember_location

    unless @project.quota_available?("PostgresEmberCount", 1)
      fail Validation::ValidationFailed.new("size" => "Quota exceeded: the project already has as many embers as it is allowed")
    end

    name = typecast_params.nonempty_str("name")
    Validation.validate_name(name) if name

    ember = postgres_ember_create_with_capacity(
      location:, name:,
      pg_version: typecast_params.nonempty_str("pg_version") || "18",
      database: typecast_params.nonempty_str("database") || "postgres",
    )
    audit_log(ember, "create")
    if api?
      response.status = 201
      Serializers::PostgresEmber.serialize(ember, include_credentials: true)
    else
      flash["notice"] = "Ember created"
      request.redirect ember
    end
  end

  # An ember is addressed without a location in its URL, so the location is a
  # create-time parameter. Anything the project cannot see is not a location as
  # far as it is concerned.
  def postgres_ember_location
    requested = typecast_params.nonempty_str("location")
    dataset = Location.for_project(@project.id)
    location = requested ? dataset[display_name: requested] : dataset[name: "hetzner-fsn1"]
    unless location
      fail Validation::ValidationFailed.new("location" => "is not a valid location")
    end
    location
  end

  def postgres_ember_create_with_capacity(**)
    PostgresEmberOperations.create(project_id: @project.id, **)
  rescue EmberOperations::NoCapacity => e
    Clog.emit("ember create refused", {project: @project.ubid, error: e.message})
    fail CloverError.new(503, "NoCapacity", "No capacity for an ember right now, please try again")
  end

  # Audit logging is the caller's job: an anonymous caller has no account to
  # attribute the action to.
  def postgres_ember_action(ember, action)
    case action
    when "pause"
      # Asynchronous: pausing is not something the caller waits on, and the
      # nexus already knows how to do it.
      ember.incr_pause
    when "resume"
      begin
        EmberOperations.resume(ember.ember)
      rescue EmberOperations::NoCapacity
        fail CloverError.new(503, "NoCapacity", "No capacity to resume this ember right now")
      end
    when "reset-password"
      postgres_ember_reset_password(ember)
    end
    Serializers::PostgresEmber.serialize(ember.reload, include_credentials: true)
  end

  def postgres_ember_reset_password(ember)
    password = SecureRandom.urlsafe_base64(24)
    ember.update(superuser_password: password)
    return unless ember.running? && ember.vm_host

    ember.vm_host.ember.cmd_json("sudo host/bin/ember configure :ember", ember: ember.ubid,
      stdin: {"generation" => ember.generation, "workload" => ember.ember.workload, "guest" => {"superuser_password" => password}},
      timeout: EmberOperations::HOST_TIMEOUT)
  rescue *EmberOperations::HOST_ERRORS => e
    # The stored password is now ahead of the guest's. The nexus reconciles.
    Clog.emit("ember password reset failed", {ember: ember.ubid, error: e.message})
    ember.incr_checkup
    fail CloverError.new(503, "TemporaryFailure", "Could not reach the ember to change its password")
  end

  # Move an anonymous ember into this project. The token is single use: its
  # digest is cleared, so a leaked claim URL cannot be replayed. The password
  # is kept, so the connection string an application was already given keeps
  # working; anyone who had it keeps access until the password is reset.
  def postgres_ember_claim(token)
    ember = PostgresEmber
      .where(id: Ember.where(project_id: Config.ember_service_project_id).select(:id))
      .exclude(claim_token_digest: nil)
      .all
      .find { it.claim_token_matches?(token) }
    unless ember
      fail CloverError.new(404, "ResourceNotFound", "No unclaimed ember for that token")
    end
    if ember.expired?
      fail CloverError.new(410, "Gone", "That ember has expired")
    end
    unless @project.quota_available?("PostgresEmberCount", 1)
      fail Validation::ValidationFailed.new("size" => "Quota exceeded: the project already has as many embers as it is allowed")
    end

    DB.transaction do
      ember.ember.update(project_id: @project.id, expires_at: nil)
      ember.update(claimed_at: Time.now, claim_token_digest: nil)
      ember.detachable_volume.update(project_id: @project.id)
    end
    audit_log(ember, "claim")
    return ember.reload unless api?
    Serializers::PostgresEmber.serialize(ember.reload, include_credentials: true)
  end

  # The bearer token on this surface is the ember's own, not an account's,
  # so it deliberately does not look like a personal access token.
  def anonymous_postgres_ember_token
    %r{\ABearer:?\s+(\S+)\z}i.match(env["HTTP_AUTHORIZATION"].to_s)&.captures&.first
  end

  # Anonymous creation has nothing to authenticate, so the address is all
  # there is to limit on: how many it has now, not how many it ever made, so
  # deleting one, or leaving one to be deleted, makes room for the next. Two
  # creates racing each other can both get in; that is one database over a
  # limit meant to stop abuse.
  def postgres_ember_check_anonymous_limit(ip, things)
    limit = Config.postgres_ember_anonymous_per_ip
    if PostgresEmber.anonymous_count_for(ip) >= limit
      fail CloverError.new(429, "RateLimitExceeded",
        "This address already has #{limit} #{things}. Another can be made once one of them is deleted.")
    end
  end

  # An address caught misusing the lab is told so, and where to write if
  # that is wrong, rather than given an error that invites retrying.
  def postgres_ember_check_ban(ip)
    if PostgresEmberBan.banned?(ip)
      fail CloverError.new(403, "AccessPaused", PostgresEmberBan::MESSAGE)
    end
  end

  # A name a database can be created under: a hostname label, and not one
  # shaped like an ember id, which is what a lookup tries first.
  def postgres_ember_check_name(name)
    unless name.match?(Validation::ALLOWED_NAME_PATTERN)
      fail CloverError.new(400, "InvalidRequest", "Names are lowercase letters, digits and hyphens, up to 63 of them")
    end
    if name.match?(/\A#{UBID::TYPE_EMBER}[0-9a-z]{24}\z/o)
      fail CloverError.new(400, "InvalidRequest", "Names shaped like an ember id are reserved")
    end
  end

  # Over HTTP a database can be given the name and password connecting would
  # give it, so the two ways in make the same thing.
  def anonymous_postgres_ember_create
    no_audit_log
    # Same lookup the project surface uses, so the anonymous path cannot
    # reach a location an ordinary caller could not.
    location = Location.for_project(Config.ember_service_project_id)[name: "hetzner-fsn1"]
    ip = request.ip
    name = typecast_params.nonempty_str("name")&.strip&.downcase
    postgres_ember_check_name(name) if name
    allowed_cidrs = postgres_ember_validated_cidrs(typecast_params.array(:str, "allowed_cidrs"))

    postgres_ember_check_anonymous_limit(ip, "embers")

    token = SecureRandom.urlsafe_base64(32)
    begin
      ember = PostgresEmberOperations.create(
        project_id: Config.ember_service_project_id, location:, creator_ip: ip, claim_token: token,
        pg_version: typecast_params.nonempty_str("pg_version") || "18",
        database: typecast_params.nonempty_str("database") || "postgres",
        expires_at: postgres_ember_unclaimed_expiry,
        host_label: name, password: typecast_params.nonempty_str("password"),
        allowed_cidrs:,
      )
    rescue Sequel::UniqueConstraintViolation
      fail CloverError.new(409, "AlreadyExists", "That name is already taken. Pick another name.")
    rescue EmberOperations::NoCapacity => e
      Clog.emit("anonymous ember create refused", {ip:, error: e.message})
      fail CloverError.new(503, "NoCapacity", "No capacity for an ember right now, please try again")
    end

    response.status = 201
    created = anonymous_postgres_ember_response(ember).merge(token:)
    created[:claim_url] = postgres_ember_claim_url(token) if Config.postgres_ember_claims
    created
  end

  # Unclaimed embers go once the window to claim them has passed. Where
  # nothing can be claimed there is no such window, and an ember lives until
  # it is deleted or left paused.
  def postgres_ember_unclaimed_expiry
    Time.now + Config.postgres_ember_unclaimed_ttl_seconds if Config.postgres_ember_claims
  end

  def postgres_ember_claim_url(token) = "#{Config.base_url}/postgres-ember/claim?token=#{token}"

  # What a database created by connecting to it tells the client: how long it
  # lives, and where to keep it, if the deployment lets anyone keep one.
  def postgres_ember_created_notice(pg, label, token)
    claims = Config.postgres_ember_claims
    deleted = []
    if (ttl = Config.ember_dormant_ttl_seconds)
      deleted << "after #{postgres_ember_duration(ttl)} paused"
    end
    if claims
      deleted << "after #{postgres_ember_duration(Config.postgres_ember_unclaimed_ttl_seconds)} unless claimed"
    end
    notice = "Created database #{label}. It pauses after #{postgres_ember_duration(pg.idle_timeout_seconds)} idle"
    notice << " and is deleted #{deleted.join(", or ")}" unless deleted.empty?
    notice << "."
    notice << " Claim it into a project at #{postgres_ember_claim_url(token)}" if claims
    notice
  end

  def postgres_ember_duration(seconds)
    if seconds % 86400 == 0
      "#{seconds / 86400} #{(seconds == 86400) ? "day" : "days"}"
    elsif seconds % 3600 == 0
      "#{seconds / 3600} #{(seconds == 3600) ? "hour" : "hours"}"
    elsif seconds % 60 == 0
      "#{seconds / 60} #{(seconds == 60) ? "minute" : "minutes"}"
    else
      "#{seconds} seconds"
    end
  end

  # Whoever knows a database's name and the password it was created with can
  # see how it is doing. A wrong name and a wrong password get the same
  # answer, so the lookup does not tell anyone which names are taken.
  def anonymous_postgres_ember_lookup
    no_audit_log
    ember = postgres_ember_from_hostname(typecast_params.nonempty_str!("name").strip.downcase)
    pg = ember && PostgresEmber[ember.id]
    password = typecast_params.nonempty_str!("password")
    unless pg && pg.project_id == Config.ember_service_project_id &&
        Rack::Utils.secure_compare(pg.superuser_password, password)
      fail CloverError.new(404, "ResourceNotFound", "No database with that name and password")
    end

    Serializers::PostgresEmber.serialize(pg).merge(
      host: pg.hostname(Config.postgres_gateway_hostname_suffix),
      cpu_percent_limit: ember.cpu_percent_limit,
      storage_size_gib: pg.detachable_volume.size_gib,
      # To the millisecond, so a page can say how long starting took.
      created_at: ember.created_at.iso8601(3),
      last_started_at: ember.last_started_at&.iso8601(3),
      last_paused_at: ember.last_paused_at&.iso8601,
      pauses_at: ((ember.last_activity_at + ember.idle_timeout_seconds).iso8601 if ember.running?),
      deleted_at: [ember.dormant_at, ember.expires_at].compact.min&.iso8601,
      stats: EmberOperations.stats(ember),
    ).compact
  end

  # Feedback from anyone trying embers: stored, then posted to the webhook if
  # there is one. A webhook that fails does not lose the message, so the
  # sender is thanked either way.
  # Nobody signs in to the anonymous API, so what each request carried is the
  # only account of who did what with it. Secrets are left out. Text that is
  # not valid UTF-8 is refused here, ahead of the parameter handling that
  # would otherwise fail on it.
  def postgres_ember_record_request
    invalid = false
    loggable = lambda do |value, key|
      case value
      when Hash then value.to_h { |k, v| [k.to_s, loggable.call(v, k.to_s)] }
      when Array then value.map { loggable.call(it, key) }
      when String
        invalid ||= !value.valid_encoding?
        key&.match?(/password|token|secret/i) ? "[redacted]" : value.scrub[0, 1000]
      else value
      end
    end
    Clog.emit("anonymous postgres ember request", {anonymous_request: {
      method: request.request_method, path: request.path, ip: request.ip,
      user_agent: request.user_agent.to_s.scrub[0, 300],
      authorization: request.env.key?("HTTP_AUTHORIZATION"),
      params: loggable.call(request.GET.merge(request.POST), nil),
    }})
    fail CloverError.new(400, "InvalidRequest", "Text must be valid UTF-8") if invalid
  end

  # Called from the error handler when the anonymous surface turns a request
  # away as malformed. A few such requests are nothing; a burst of them from
  # one address is probing, and tips it into an automatic ban. The ban is of
  # the exact address, never a network, so one caller cannot take out a whole
  # IPv6 block of bystanders. Anything going wrong here must never turn an
  # ordinary error response into a failure, so the caller keeps it from doing
  # so.
  def postgres_ember_autoban_strike
    ip = request.ip
    return if PostgresEmberBan.banned?(ip)
    return unless PostgresEmberStrike.note(ip)
    PostgresEmberBan.ban(ip, hours: PostgresEmberStrike::BAN_HOURS,
      reason: "auto: #{PostgresEmberStrike::LIMIT}+ malformed requests within #{PostgresEmberStrike::WINDOW_SECONDS / 60} minutes")
    Clog.emit("ember address auto-banned", {ember_autoban: {ip:, hours: PostgresEmberStrike::BAN_HOURS}})
  end

  def anonymous_postgres_ember_feedback
    no_audit_log
    name = typecast_params.str("name")&.strip
    email = typecast_params.str("email")&.strip
    message = typecast_params.nonempty_str!("message").strip
    if message.empty? || message.length > 5000 || name.to_s.length > 200 || email.to_s.length > 254
      fail CloverError.new(400, "InvalidRequest", "Feedback is up to 5000 characters, with a name and email of reasonable length")
    end
    if !email.to_s.empty? && !email.match?(/\A[^@\s]+@[^@\s]+\z/)
      fail CloverError.new(400, "InvalidRequest", "That email address does not look right")
    end
    ip = request.ip
    if PostgresEmberFeedback.recent_count_for(ip) >= 10
      fail CloverError.new(429, "RateLimitExceeded", "Thanks, that is plenty for now. Please try again in an hour.")
    end

    feedback = PostgresEmberFeedback.create(name: name.to_s.empty? ? nil : name, email: email.to_s.empty? ? nil : email, message:, ip:)
    postgres_ember_post_feedback(feedback)
    response.status = 201
    {thanks: true}
  end

  def postgres_ember_post_feedback(feedback)
    return unless (url = Config.postgres_ember_feedback_webhook_url)

    escape = ->(text) { text.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;") }
    from = [escape.call(feedback.name || "Someone"), feedback.email && "<mailto:#{escape.call(feedback.email)}|#{escape.call(feedback.email)}>"].compact.join(" ")
    text = "*Agentic Postgres feedback* from #{from} (#{feedback.ip})\n" +
      escape.call(feedback.message).lines.map { "> #{it}" }.join
    Excon.post(url, body: {text:}.to_json, headers: {"Content-Type" => "application/json"},
      expects: 200, connect_timeout: 5, read_timeout: 5, write_timeout: 5)
  rescue Excon::Error => e
    Clog.emit("feedback webhook failed", {feedback: feedback.id, error: e.message})
  end

  # The token is shown once, at create, so everything after that is the
  # ordinary representation plus the credentials the caller came for.
  def anonymous_postgres_ember_response(ember)
    Serializers::PostgresEmber.serialize(ember, include_credentials: true)
  end

  # The first label of the SNI name, the only way a client names an ember to
  # the gateway: its id, or the name it was created by connecting to.
  def postgres_ember_from_hostname(host)
    label = host.split(".").first
    return nil if label.nil? || label.empty?
    id = UBID.to_uuid(label)
    pg = if id && UBID.uuid_class_match?(id, PostgresEmber)
      PostgresEmber[id]
    else
      PostgresEmber.first(host_label: label)
    end
    pg&.ember
  end

  # The first connection to a name nobody has taken creates the database it
  # names, the way an anonymous POST /postgres-ember does: in the service
  # project, counted against the client's address, claimable, and gone if
  # nobody claims it. Its superuser password is the one that connection gave,
  # which the gateway asked for in the clear, inside TLS, for this connection
  # only. A name already taken answers with its route, so a race between two
  # first connections leaves one database and a failed login for the loser.
  def postgres_ember_create_on_connect
    ip = typecast_params.nonempty_str!("client_ip")
    postgres_ember_check_ban(ip)
    label = typecast_params.nonempty_str!("host").split(".").first.to_s
    if (existing = postgres_ember_from_hostname(label))
      return postgres_ember_route_response(existing)
    end

    unless typecast_params.nonempty_str("user") == "postgres"
      fail CloverError.new(400, "InvalidRequest", "Connect as user postgres to create a database")
    end
    postgres_ember_check_name(label)
    database = typecast_params.nonempty_str("database") || "postgres"
    unless database.match?(/\A[a-z_][a-z0-9_]{0,62}\z/)
      fail CloverError.new(400, "InvalidRequest", "Database names are lowercase letters, digits and underscores")
    end

    postgres_ember_check_anonymous_limit(ip, "databases")

    token = SecureRandom.urlsafe_base64(32)
    begin
      pg = PostgresEmberOperations.create(
        project_id: Config.ember_service_project_id,
        location: Location.for_project(Config.ember_service_project_id)[name: "hetzner-fsn1"],
        creator_ip: ip, claim_token: token, database:, host_label: label,
        password: typecast_params.nonempty_str!("password"),
        expires_at: postgres_ember_unclaimed_expiry,
      )
    rescue Sequel::UniqueConstraintViolation
      return postgres_ember_route_response(postgres_ember_from_hostname(label))
    rescue EmberOperations::NoCapacity => e
      Clog.emit("ember create on connect refused", {ip:, error: e.message})
      fail CloverError.new(503, "NoCapacity", "No capacity for a database right now, please try again")
    end

    response.status = 201
    postgres_ember_route_response(pg.ember).merge("notice" => postgres_ember_created_notice(pg, label, token))
  end

  # A list of CIDRs a database accepts connections from, or nil to validate and
  # normalise one that was given. Networks are what a database owner locks it
  # down to: only a client whose address falls in one may connect, which is how
  # a database is made private to a known set of sources.
  def postgres_ember_validated_cidrs(value)
    return if value.nil?
    fail CloverError.new(400, "InvalidRequest", "allowed_cidrs must be a list of CIDRs") unless value.is_a?(Array)
    value.map do |entry|
      NetAddr.parse_net(entry.to_s).to_s
    rescue
      fail CloverError.new(400, "InvalidRequest", "#{entry.inspect} is not a valid CIDR")
    end
  end

  # Replaces a database's source allow list. An empty list opens it to any
  # address again, which is the default a database is created with.
  def postgres_ember_set_allowed_cidrs(ember)
    cidrs = postgres_ember_validated_cidrs(typecast_params.array(:str, "allowed_cidrs")) || []
    ember.update(allowed_cidrs: cidrs.empty? ? nil : Sequel.pg_array(cidrs, "cidr"))
    Serializers::PostgresEmber.serialize(ember.reload, include_credentials: true)
  end

  def postgres_ember_route_response(ember)
    pg = PostgresEmber[ember.id]
    {
      "ember_id" => ember.ubid,
      "state" => ember.state,
      "target_ip6" => ember.ip6&.to_s,
      "port" => 5432,
      # Only these addresses may connect; empty means anyone, which is what an
      # unrestricted database sends. The gateway turns the rest away.
      "allowed_cidrs" => pg&.allowed_cidrs&.map(&:to_s) || [],
      # Absent by design: the hop is encrypted below PostgreSQL, so the
      # ember has no certificate of its own and the gateway connects in
      # plaintext. Setting upstream_tls here is what would switch it back.
      "upstream_tls" => false,
    }
  end

  # Which of the hosts a gateway still has cached no longer describe a running
  # ember.
  #
  # This piggybacks on the activity report because it is the only channel that
  # already runs in the right direction: a gateway's admin port, which would
  # take a pushed invalidation, is bound to localhost. Without it a gateway
  # keeps routing to an ember that has been paused until its own TTL runs
  # out, and a reconnect in that window pays a dial timeout first.
  def stale_routes(cached)
    return [] unless cached.is_a?(Array)

    by_id = cached.first(MAX_CACHED_ROUTES_REPORTED).to_h do |host|
      [UBID.to_uuid(host.to_s.split(".").first.to_s), host]
    end
    by_id.delete(nil)
    return [] if by_id.empty?

    running = Ember.where(id: by_id.keys, state: "running").select_map(:id)
    # Anything the gateway has that is not running here: paused, moving, or
    # gone entirely.
    by_id.except(*running).values
  end

  MAX_CACHED_ROUTES_REPORTED = 1000

  # Fold a batch of gateway reports into last_activity_at. Idle detection is
  # the only consumer, so the newest timestamp wins and anything older is
  # ignored rather than moving the clock backwards.
  def apply_activity_reports(reports)
    reports.each do |report|
      next unless report.is_a?(Hash)
      id = UBID.to_uuid(report["ember_id"].to_s)
      next unless id && UBID.uuid_class_match?(id, Ember)

      at = begin
        Time.parse(report["last_activity_at"].to_s)
      rescue ArgumentError, TypeError
        Time.now
      end
      Ember
        .where(id:)
        .where { last_activity_at < at }
        .update(last_activity_at: at)
    end
  end
end

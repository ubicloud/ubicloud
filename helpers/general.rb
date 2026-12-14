# frozen_string_literal: true

class Clover < Roda
  # Designed only for compatibility with existing mocking in the specs
  def self.authorized_project(account, project_id)
    account.projects_dataset[Sequel[:project][:id] => project_id, :visible => true]
  end

  class RodaRequest
    def accepts_json?
      env["HTTP_ACCEPT"]&.include?("application/json")
    end

    # Accept PATCH for API, but POST for web, so web requests to the
    # path are not forced to use javascript.
    def patch(*a, &)
      if api?
        super
      else
        post(*a, "patch", &)
      end
    end

    # Accept DELETE for API, but POST for web, so web requests to the
    # path are not forced to use javascript.
    def delete(*a, &)
      if api?
        super
      else
        post(*a, "delete", &)
      end
    end

    def rename(object, perm:, serializer:, template_prefix:)
      post "rename" do
        scope.instance_exec do
          authorize(perm, object)
          handle_validation_failure("#{template_prefix}/show") { @page = "settings" }
          name = typecast_body_params.nonempty_str!("name")

          if name == object.name
            no_audit_log
          else
            if object.is_a?(KubernetesCluster)
              Validation.validate_kubernetes_name(name)
            elsif object.is_a?(KubernetesNodepool)
              Validation.validate_kubernetes_name(name)
            else
              Validation.validate_name(name)
            end

            DB.transaction do
              object.update(name:)
              yield if block_given?
              audit_log(object, "rename")
            end
          end

          if api?
            serializer.serialize(object)
          else
            flash["notice"] = "Name updated"
            request.redirect object, "/settings"
          end
        end
      end
    end

    def show_object(object, actions:, perm:, template:)
      return unless web?

      get actions do |page|
        scope.instance_exec do
          authorize(perm, object)

          response.headers["cache-control"] = "no-store"
          @page = page
          view template
        end
      end
    end
  end

  class RodaResponse
    API_DEFAULT_HEADERS = DEFAULT_HEADERS.merge("content-type" => "application/json").freeze
    WEB_DEFAULT_HEADERS = DEFAULT_HEADERS.merge(
      "content-type" => "text/html",
      "x-frame-options" => "deny",
      "x-content-type-options" => "nosniff",
    )
    # simplecov:disable
    if Config.production?
      WEB_DEFAULT_HEADERS["strict-transport-security"] = "max-age=63072000; includeSubDomains"
    end
    # simplecov:enable
    WEB_DEFAULT_HEADERS.freeze

    attr_accessor :json

    def default_headers
      json ? API_DEFAULT_HEADERS : WEB_DEFAULT_HEADERS
    end
  end

  AUDIT_LOG_DS = DB[:audit_log].returning(nil)
  SUPPORTED_ACTIONS = Set.new(<<~ACTIONS.split.each(&:freeze)).freeze
    accept_invitation
    add_aaaa_record
    add_cert_auth_user
    add_invitation
    add_member
    associate
    attach_vm
    cancel_storage_auto_scale
    connect
    create
    create_backup_credentials
    create_cert
    create_replica
    create_version
    decline_invitation
    delete_all_cache_entries
    destroy
    destroy_invitation
    destroy_version
    detach_vm
    disable_cache
    disable_cache_scope
    disable_premium
    disable_ssl
    disassociate
    disconnect
    enable_cache
    enable_cache_scope
    enable_premium
    enable_ssl
    promote_read_replica
    recycle
    remove_account
    remove_cert_auth_user
    remove_member
    rename
    reset_superuser_password
    restart
    restore
    restrict
    retire
    set_backup_schedule
    set_maintenance_window
    start
    stop
    unrestrict
    update
    update_billing
    update_config
    update_invitation
    update_latest_version
    upgrade
  ACTIONS

  def audit_log(object, action, objects = [], project_id: @project.id)
    raise "unsupported audit_log action: #{action}" unless SUPPORTED_ACTIONS.include?(action)

    subject_id = current_account.id
    ubid_type = object.class.ubid_type

    object_ids = Array(objects).map do
      case it
      when Sequel::Model
        it.id
      when String
        if it.length == 26
          UBID.to_uuid(it)
        else
          it
        end
      else
        it
      end
    end

    object_ids.compact!
    object_ids.unshift(object.id) unless object.is_a?(Project)
    object_ids = Sequel.pg_array(object_ids, :uuid)
    AUDIT_LOG_DS.insert(project_id:, ubid_type:, action:, subject_id:, object_ids:)
  end

  def before_authenticated_hash_branches
    # nothing, only existing for setting up test-specific code
  end

  def before_main_hash_branches
    # nothing, only existing for setting up test-specific code
  end

  def no_audit_log
    # Do nothing, this is a no-op method only used to check in the specs
    # that all non-GET requests have some form of audit logging, as an explicit
    # indication that audit logging is not needed
    nil
  end

  def set_account_source
    if (source = typecast_params.nonempty_str("source")) && /\A[-a-z0-9]{1,32}\z/.match?(source)
      if (detail = typecast_params.nonempty_str("source_detail"))
        detail.gsub!(/[^-a-z0-9A-Z]/, "")
        detail = detail[0...36]
        detail = nil if detail.empty?
      end
      session["account_source"] = [[source, detail]]
    end
  end

  def before_rodauth_create_account(account, name)
    unless Config.clover_allow_account_creation
      flash["error"] = "Account creation is not enabled for this Ubicloud installation"
      request.redirect "/login"
    end

    account[:id] = Account.generate_uuid
    account[:name] = name
    Validation.validate_account_name(account[:name])
  end

  def after_rodauth_create_account(account_id)
    account = Account[account_id]
    project = account.default_project = account.create_project_with_default_policy("Default")
    UsageAlert.create(project_id: project.id, user_id: account_id, name: "New Account Default", cutoff: false, limit: 250)
    UsageAlert.create(project_id: project.id, user_id: account_id, name: "-", cutoff: true, limit: 1000)
    if (sources = session["account_source"])
      DB[:account_source].import([:account_id, :source, :detail], sources.map { [account.id, *it] })
    end
    Strand.create(prog: "CheckDomainBlacklist", label: "start", stack: [{subject_id: account_id}])
  end

  def current_account_id
    rodauth.session_value
  end

  def current_personal_access_token_id
    rodauth.session["pat_id"]
  end

  def check_cutoff(project: @project, web: web?, status: 400)
    if project.cutoff?
      if web
        flash["error"] = "This project has been cut off from additional spending."
        request.redirect billing_path
      else
        response.status = status
        response.write({error: {code: 400, type: "InvalidRequest", message: "This project has been cut off from additional spending."}}.to_json)
        request.halt
      end
    end
  end

  def check_found_object(obj)
    unless obj
      response.status = if request.delete? && request.remaining_path.empty?
        no_authorization_needed if @still_need_authorization
        204
      else
        404
      end
      request.halt
    end
  end

  def no_authorization_needed
    # Do nothing, this is a no-op method only used to check in the specs
    # that all requests have some form of authorization, or an explicit
    # indication that additional authorization is not needed
    nil
  end

  private def each_authorization_id
    return to_enum(:each_authorization_id) unless block_given?

    yield current_account_id
    if (pat_id = current_personal_access_token_id)
      yield pat_id
    end
    nil
  end

  private def oidc_group_subject_tags_ds
    if web? && (groups = session["oidc_groups"])
      prefix = session["oidc_group_prefix"]
      @project.subject_tags_dataset.select(:id).where(name: groups.map { prefix + it })
    end
  end

  OIDC_GROUPS_REFRESH_INTERVAL = 600

  private def refresh_oidc_groups_if_stale
    return unless web?
    return unless (refresh_token = session["oidc_refresh_token"])
    return if Time.now.to_i - session["oidc_groups_refreshed_at"].to_i < OIDC_GROUPS_REFRESH_INTERVAL

    provider = begin
      OidcProvider[UBID.to_uuid(session["oidc_provider_id"])]
    rescue UBIDParseError, NoMethodError
      # Malformed or missing provider id in the session; shouldn't happen
      # since it's only ever set from a route-validated ubid, but don't
      # crash the request over corrupted session data.
      # simplecov:disable
      nil
      # simplecov:enable
    end

    unless provider
      # Provider row not found locally: a local data/config issue, not an
      # IdP decision. Keep cached groups rather than treating this the same
      # as a revoked token.
      Clog.emit("OIDC provider not found, keeping cached groups", oidc_provider_missing: {})
      session["oidc_groups_refreshed_at"] = Time.now.to_i
      return
    end

    begin
      result = provider.refresh_groups(refresh_token)
    rescue ::OidcProvider::RefreshError => e
      # Transient failure (IdP blip, network error, unexpected response): keep
      # the cached groups and back off until the next interval, rather than
      # failing the request or treating this the same as a revoked token.
      Clog.emit("OIDC refresh failed, keeping cached groups", oidc_refresh_error: {error: e.message})
      session["oidc_groups_refreshed_at"] = Time.now.to_i
      return
    end

    if result
      groups, rotated_refresh_token = result
      session["oidc_refresh_token"] = rotated_refresh_token if rotated_refresh_token
      session["oidc_groups"] = groups
      session["oidc_groups_refreshed_at"] = Time.now.to_i
      Clog.emit("OIDC groups refreshed", oidc_groups_refreshed: {groups: session["oidc_groups"]})
    else
      session.delete("oidc_groups")
      session.delete("oidc_refresh_token")
      Clog.emit("OIDC refresh token invalid, cleared cached groups", oidc_refresh_invalid: {})
    end
  end

  private def subject_match_predicate(subject_id)
    if (ds = oidc_group_subject_tags_ds)
      super | {subject_id: ds}
    else
      super
    end
  end

  private def recursive_tag_query(type, values, project_id: nil)
    if type == :subject && (ds = oidc_group_subject_tags_ds)
      values = ds.union(DB.values([[Sequel.cast(values, :uuid)]]), from_self: false, all: true)
    end
    super
  end

  def metrics_response(definitions, resource_ubid, tsdb_client)
    unless tsdb_client
      raise CloverError.new(404, "NotFound", "Metrics are not configured for this instance")
    end

    start_time, end_time = typecast_params.str(%w[start end].freeze)
    start_time = start_time ? Validation.validate_rfc3339_datetime_str(start_time, "start") : (Time.now.utc - 60 * 30)
    end_time = end_time ? Validation.validate_rfc3339_datetime_str(end_time, "end") : Time.now.utc

    start_ts = start_time.to_i
    end_ts = end_time.to_i

    if end_ts < start_ts
      raise CloverError.new(400, "InvalidRequest", "End timestamp must be greater than start timestamp")
    end

    if end_ts - start_ts > 31 * 24 * 60 * 60 + 5 * 60
      raise CloverError.new(400, "InvalidRequest", "Maximum time range is 31 days")
    end

    if start_ts < Time.now.utc.to_i - 31 * 24 * 60 * 60
      raise CloverError.new(400, "InvalidRequest", "Cannot query metrics older than 31 days")
    end

    metrics = if (metric_key = typecast_params.str("key"))
      key = definitions.keys.find { it.name == metric_key }

      unless key
        raise CloverError.new(400, "InvalidRequest", "Invalid metric name")
      end

      {key => definitions[key]}
    else
      definitions
    end

    results = metrics.map do |key, metric_definition|
      series_results = metric_definition.series.filter_map do |s|
        query = s.query.gsub("$ubicloud_resource_id", resource_ubid)
        begin
          series_query_result = tsdb_client.query_range(query:, start_ts:, end_ts:)

          # This can be a two cases:
          # 1. Missing data (e.g. no data for the given time range)
          # 2. No data for the given query (maybe bad query)
          next if series_query_result.empty?

          # Combine labels with configured series labesls.
          series_query_result.each { it["labels"].merge!(s.labels) }

          series_query_result
        rescue VictoriaMetrics::ClientError => e
          Clog.emit("Could not query VictoriaMetrics", {victoria_metrics_query_failure: {error: e.message, query:}})

          if metric_key
            raise CloverError.new(500, "InternalError", "Internal error while querying metrics", {query:})
          end
        end
      end

      {
        key: key.to_s,
        name: metric_definition.name,
        unit: metric_definition.unit,
        description: metric_definition.description,
        series: series_results.flatten,
      }
    end

    {metrics: results}
  end

  def authorize(actions, object_id)
    if @project_permissions && (object_id == @project || object_id == @project.id)
      fail Authorization::Unauthorized unless has_project_permission(actions)
    else
      each_authorization_id do |id|
        super(@project, id, actions, object_id)
      end
    end
  end

  def has_permission?(actions, object_id)
    each_authorization_id.all? do |id|
      super(@project, id, actions, object_id)
    end
  end

  def all_permissions(object_id)
    each_authorization_id.map do |id|
      super(@project, id, object_id)
    end.reduce(:&)
  end

  def dataset_authorize(ds, actions)
    each_authorization_id do |id|
      ds = super(ds, @project.id, id, actions)
    end
    ds
  end

  def has_project_permission(actions)
    if actions.is_a?(Array)
      !@project_permissions.intersection(actions).empty?
    else
      @project_permissions.include?(actions)
    end
  end

  def current_account
    return @current_account if defined?(@current_account)

    @current_account = Account[rodauth.session_value]
  end

  def authorized_object(key:, perm:, association: nil, id: nil, name: nil, ds: @project.send(:"#{association}_dataset"), location_id: nil)
    if name || (id ||= typecast_params.ubid_uuid(key))
      ds = dataset_authorize(ds, perm)
      ds = ds.where(location_id:) if location_id
      name ? ds.first(name:) : ds.first(id:)
    end
  end

  def check_visible_location
    # If location previously retrieved in project/location route, check that it is visible
    # This is called when creating resources in the api routes.
    #
    # If location not previously retrieved, require it be visible or tied to the current project
    # when retrieving it.  This is called when creating resources in the web routes.
    visible_location_names = @project.visible_location_names
    @location ||= if (id = typecast_params.ubid_uuid("location"))
      Location.visible_or_for_project(@project.id, visible_location_names).first(id:)
    end
    handle_invalid_location(visible_location_names) unless @location&.visible_or_for_project?(@project.id, visible_location_names)
  end

  def handle_invalid_location(visible_location_names = @project.visible_location_names)
    if api?
      # Only show locations globally visible or tied to the current project.
      valid_locations = Location.visible_or_for_project(@project.id, visible_location_names).select_order_map(:display_name)
      response.write({error: {
        code: 404,
        type: "InvalidLocation",
        message: "Validation failed for following path components: location",
        details: {location: "Given location is not a valid location. Available locations: #{valid_locations.join(", ")}"},
      }}.to_json)
    end

    response.status = 404
    request.halt
  end

  def fetch_location_based_prices(*resource_types)
    # We use 1 month = 672 hours for conversion. Number of hours
    # in a month changes between 672 and 744, We are  also capping
    # billable hours to 672 while generating invoices. This ensures
    # that users won't see higher price in their invoice compared
    # to price calculator and also we charge same amount no matter
    # the number of days in a given month.
    BillingRate.rates.filter { resource_types.include?(it["resource_type"]) }
      .group_by { [it["resource_type"], it["resource_family"], it["location"]] }
      .map { |_, brs| brs.max_by { it["active_from"] } }
      .each_with_object(Hash.new { |h, k| h[k] = h.class.new(&h.default_proc) }) do |br, hash|
      hash[br["location"]][br["resource_type"]][br["resource_family"]] = {
        hourly: br["unit_price"].to_f * 60,
        monthly: br["unit_price"].to_f * 60 * 672,
      }
    end
  end

  def default_rodauth_name
    api? ? :api : nil
  end
end

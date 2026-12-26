# frozen_string_literal: true

require_relative "model"

require "countries"
require "roda"
require "tilt"
require "tilt/erubi"
require "openssl"

class CloverAdmin < Roda
  include AuditLog

  TableLink = Data.define(:value, :link)

  def table_link(...)
    TableLink.new(...)
  end

  TableFormButton = Data.define(:text, :attributes)

  def table_form_button(text, **attributes)
    TableFormButton.new(text, attributes)
  end

  TableCost = Data.define(:cost, :digits) do
    def to_s
      cost ? format("$%.#{digits}f", cost).gsub(/(\d)(?=(\d{3})+(?!\d))/, '\1,') : "-"
    end
  end

  def table_cost(cost, digits: 2)
    TableCost.new(cost:, digits:)
  end

  Unreloader.record_dependency("lib/audit_log.rb", __FILE__)

  MIN_AUDIT_LOG_END_DATE = Date.new(2025, 6)

  AUDIT_LOG_PARAM_MAP = Hash.new("object")
  AUDIT_LOG_PARAM_MAP["Project"] = "project"
  AUDIT_LOG_PARAM_MAP["Account"] = "subject"
  AUDIT_LOG_PARAM_MAP.freeze

  # simplecov:disable
  if Config.development?
    plugin :exception_page

    class RodaRequest
      def assets
        exception_page_assets
        super
      end
    end
  end

  default_fixed_locals = if Config.production? || Config.frozen_test?
    "()"
  # simplecov:enable
  else
    "(_no_kw: nil)"
  end

  plugin :render, views: "views/admin", escape: true, assume_fixed_locals: true, template_opts: {
    chain_appends: !defined?(SimpleCov),
    freeze: true,
    skip_compiled_encoding_detection: true,
    scope_class: self,
    default_fixed_locals:,
    extract_fixed_locals: true,
  }

  # simplecov:disable
  if Config.test? && defined?(SimpleCov)
    plugin :render_coverage, dir: "coverage/views/admin"
  end

  plugin :ip_from_header, Config.ip_from_header if Config.ip_from_header
  # simplecov:enable

  plugin :part
  plugin :public
  plugin :flash
  plugin :h
  plugin :disallow_multipart_parsing

  plugin :content_security_policy do |csp|
    csp.default_src :none
    csp.style_src :self
    csp.img_src :self    # /favicon.ico
    csp.script_src :self # webauthn
    csp.form_action :self
    csp.base_uri :none
    csp.frame_ancestors :none
  end

  plugin :sessions,
    key: "_CloverAdmin.session",
    env_key: "clover.admin.session",
    cookie_options: {secure: !(Config.development? || Config.test?)},
    secret: OpenSSL::HMAC.digest("SHA512", Config.clover_session_secret, "admin-site")

  UBID_REGEXP = /\A[a-tv-z0-9]{26}\z/
  UUID_REGEXP = /\A[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\z/i

  plugin :typecast_params_sized_integers, sizes: [64], default_size: 64
  plugin :typecast_params do
    handle_type(:ubid) do
      it if UBID_REGEXP.match?(it)
    end

    handle_type(:uuid) do
      it if UUID_REGEXP.match?(it)
    end

    handle_type(:ubid_uuid) do
      UBID.to_uuid(it) if UBID_REGEXP.match?(it)
    end
  end

  plugin :symbol_matchers
  symbol_matcher(:ubid, /([a-tv-z0-9]{26})/, segment: true)
  symbol_matcher(:ubid_uuid, :ubid) { UBID.to_uuid(it) }

  plugin :not_found do
    raise "admin route not handled: #{request.path}" if Config.test? && !ENV["DONT_RAISE_ADMIN_ERRORS"]

    @page_title = "File Not Found"
    if (ubid = request.path.split("/").find { UBID_REGEXP.match?(it) })
      view(content: "<p>Try <a href=\"/archived-record-by-id?id=#{h ubid}\">searching archived records</a></p>")
    else
      view(content: "")
    end
  end

  plugin :route_csrf do |token|
    flash.now["error"] = "An invalid security token submitted with this request, please try again"
    @page_title = "Invalid Security Token"
    view(content: "")
  end

  plugin :error_handler do |e|
    # simplecov:disable
    next exception_page(e, assets: true) if Config.development?
    # simplecov:enable

    raise e if Config.test? && !ENV["DONT_RAISE_ADMIN_ERRORS"]

    @page_title = case e
    when CloverError
      "#{e.type}: #{e.message}"
    when Roda::RodaPlugins::DisallowMultipartParsing::Error
      response.status = 400
      "Invalid Request: #{e.message}"
    else
      Clog.emit("admin route exception", Util.exception_to_hash(e, into: {request: request.inspect}))
      "Internal Server Error"
    end
    view(content: "")
  end

  plugin :forme_route_csrf
  Forme.register_config(:clover_admin, base: :default, labeler: :explicit)
  Forme.default_config = :clover_admin

  def self.create_admin_account(login)
    if Config.production? && defined?(Pry)
      raise "cannot create admin account in production via pry as it would log the password"
    end

    password = SecureRandom.urlsafe_base64(16)
    rodauth.create_account(login:, password:)
    Clog.emit("Created admin account", {admin_account_created: login})
    password
  end

  def linkify_ubids(body)
    h(body).gsub(/\b(?:[a-tv-z0-9]{26}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/) do |id|
      uuid = id if id.include?("-")
      ubid = uuid ? UBID.to_ubid(uuid) : id
      if (klass = UBID.class_for_ubid(ubid))
        link = "<a class=\"ubid\" href=\"/model/#{klass}/#{ubid}\">#{ubid}</a>"
        uuid ? "#{uuid} [#{link}]" : link
      else
        id
      end
    end
  end

  def format_bytes(bytes)
    if bytes < 1024
      "#{bytes.round}B"
    elsif bytes < 1024**2
      "#{(bytes / 1024.0).round(1)}KiB"
    elsif bytes < 1024**3
      "#{(bytes / 1024.0**2).round(1)}MiB"
    else
      "#{(bytes / 1024.0**3).round(1)}GiB"
    end
  end

  def format_seconds(s)
    m, s = s.divmod(60)
    h, m = m.divmod(60)
    "%02d:%02d:%02d" % [h, m, s]
  end

  COGS_LOCATION_IDS = [Location::HETZNER_FSN1_ID, Location::HETZNER_HEL1_ID, Location::LEASEWEB_WDC02_ID, Location::GITHUB_RUNNERS_ID].freeze
  BIGDECIMAL_ZERO = BigDecimal(0)

  def cogs_summary(hosts)
    monthly_usd = hosts.sum(BIGDECIMAL_ZERO) { it[:monthly_usd] || 0 }
    sellable_vcpus = hosts.sum { it[:sellable_vcpus] }
    per_2vcpu_usd = monthly_usd / sellable_vcpus * 2 if sellable_vcpus.positive?
    [hosts.size, monthly_usd, sellable_vcpus, per_2vcpu_usd]
  end

  def cogs_usage(group, used_key, total_key)
    used = group.sum { it[used_key] }
    total = group.sum { it[total_key] }
    total.positive? ? "#{used} / #{total} (#{(used * 100.0 / total).round}%)" : "#{used} / #{total}"
  end

  def cogs_vcpus(group, key)
    vcpus = group.sum(BIGDECIMAL_ZERO) { it[key] || 0 }
    (vcpus % 1).zero? ? vcpus.to_i : vcpus.to_s("F")
  end

  def cogs_row(group, labels)
    count, monthly_usd, sellable_vcpus, per_2vcpu_usd = cogs_summary(group)
    labels.merge("Host Count" => count, "Sellable vCPUs" => sellable_vcpus,
      "Total vCPUs" => cogs_usage(group, :used_vcpus, :total_vcpus),
      "Total Hugepages" => cogs_usage(group, :used_hugepages_1g, :total_hugepages_1g),
      "VM vCPUs" => cogs_vcpus(group, :vm_vcpus),
      "PG vCPUs" => cogs_vcpus(group, :pg_vcpus),
      "K8s vCPUs" => cogs_vcpus(group, :k8s_vcpus),
      "Per 2 vCPU Cost" => table_cost(per_2vcpu_usd), "Monthly Cost" => table_cost(monthly_usd))
  end

  def cogs_runner_row(group, labels)
    count, monthly_usd, sellable_vcpus, per_2vcpu_usd = cogs_summary(group)
    weekly_usd = monthly_usd / 30 * 7
    labels.merge("Host Count" => count, "Sellable vCPUs" => sellable_vcpus,
      "Per 2 vCPU Cost" => table_cost(per_2vcpu_usd), "Weekly Cost" => table_cost(weekly_usd),
      "Total vCPUs" => cogs_usage(group, :used_vcpus, :total_vcpus),
      "Total Hugepages" => cogs_usage(group, :used_hugepages_1g, :total_hugepages_1g))
  end

  def _classes
    classes = []
    Sequel::Model.subclasses.each do |c|
      classes << c if yield c
      c.subclasses.each do |sc|
        classes << sc if yield sc
      end
    end
    classes.sort_by!(&:name)
  end

  def available_classes
    _classes { it < ResourceMethods::InstanceMethods }
  end

  def customer_vm_dataset
    vm = Sequel[:vm]
    customer_project_id = Sequel.function(:coalesce, Sequel[:pg][:project_id], Sequel[:kc][:project_id], Sequel[:gi][:project_id], vm[:project_id])
    DB[:vm]
      .left_join(Sequel[:postgres_server].as(:ps), vm_id: vm[:id])
      .left_join(Sequel[:postgres_resource].as(:pg), id: Sequel[:ps][:resource_id])
      .left_join(Sequel[:kubernetes_node].as(:kn), vm_id: vm[:id])
      .left_join(Sequel[:kubernetes_cluster].as(:kc), id: Sequel[:kn][:kubernetes_cluster_id])
      .left_join(Sequel[:github_runner].as(:gr), vm_id: vm[:id])
      .left_join(Sequel[:github_installation].as(:gi), id: Sequel[:gr][:installation_id])
      .select(
        vm[:id].as(:vm_id),
        vm[:name].as(:vm_name),
        vm[:vcpus],
        vm[:created_at],
        vm[:vm_host_id],
        customer_project_id.as(:project_id),
        Sequel[:pg][:id].as(:pg_resource_id),
        Sequel[:pg][:name].as(:pg_resource_name),
        Sequel[:kc][:id].as(:kubernetes_cluster_id),
        Sequel[:kc][:name].as(:kubernetes_cluster_name),
        Sequel[:gr][:id].as(:github_runner_id),
        Sequel[:gi][:name].as(:github_installation_name),
      )
      .from_self(alias: :cvm)
  end

  # Classify a customer_vm_dataset row into a [type, resource_link] pair.
  def customer_resource_type(row)
    if row[:pg_resource_id]
      ["PostgreSQL", table_link(row[:pg_resource_name], "/model/PostgresResource/#{UBID.to_ubid(row[:pg_resource_id])}")]
    elsif row[:kubernetes_cluster_id]
      ["Kubernetes", table_link(row[:kubernetes_cluster_name], "/model/KubernetesCluster/#{UBID.to_ubid(row[:kubernetes_cluster_id])}")]
    elsif row[:github_runner_id]
      ["GitHub Runner", table_link(row[:github_installation_name], "/model/GithubRunner/#{UBID.to_ubid(row[:github_runner_id])}")]
    else
      ["VM", nil]
    end
  end

  # Email of the earliest-created account per project (one row per project via
  # DISTINCT ON), used to make customers identifiable since project names are
  # frequently just "Default".
  def customer_email_dataset
    DB[:access_tag]
      .join(:accounts, id: Sequel[:access_tag][:hyper_tag_id])
      .distinct(Sequel[:access_tag][:project_id])
      .order(Sequel[:access_tag][:project_id], Sequel[:accounts][:created_at], Sequel[:accounts][:email])
      .select(
        Sequel[:access_tag][:project_id],
        Sequel[:accounts][:email],
      )
  end

  # Human-readable project label combining the project name with its account
  # email, when present.
  def project_label(name, email)
    email ? "#{name} (#{email})" : name
  end

  # SQL for a project's quota override, falling back to the default for its reputation.
  def effective_quota_expr(quota_default, override_value, reputation)
    Sequel.function(
      :coalesce,
      override_value,
      Sequel.case(
        {"new" => quota_default["new_value"], "verified" => quota_default["verified_value"], "limited" => quota_default["limited_value"]},
        nil,
        reputation,
      ),
    )
  end

  ROLLOUT_SEMAPHORE_OPTIONS = Prog::RolloutSemaphore::ALLOWED_SEMAPHORES_PER_RESOURCE_TYPE.flat_map do |klass, semaphores|
    semaphores.map { "#{klass.name} - #{it}" }
  end.freeze

  # POST paths still allowed for read-only (viewer) admin accounts.
  VIEWER_ALLOWED_POST_PATHS = ["/theme/"].freeze

  skip_webauthn_requirement = Config.development? && Config.clover_admin_development_no_webauthn?
  admin_oidc_provider_id = Config.clover_admin_oidc_provider_id

  plugin :rodauth, route_csrf: true do
    enable :argon2, :login, :logout, :webauthn, :change_password, :close_account, :internal_request,
      :audit_logging

    internal_request_configuration do
      enable :create_account
      require_email_address_logins? false
      password_meets_requirements? do |password|
        # uses a randomly generated password
        true
      end
    end

    uses_instance_variables(:@_webauthn_credential_id)

    admin_uri = if Config.test?
      URI("http://admin.ubicloud.com")
    else
      # simplecov:disable
      URI(Config.admin_url)
      # simplecov:enable
    end
    domain admin_uri.host
    base_url admin_uri.to_s

    already_logged_in { redirect "/" }

    accounts_table :admin_account
    password_hash_table :admin_password_hash
    webauthn_keys_table :admin_webauthn_key
    webauthn_user_ids_table :admin_webauthn_user_id
    login_column :login
    audit_logging_table :admin_account_authentication_audit_log
    # simplecov:disable
    if admin_oidc_provider_id
      enable :omniauth
      omniauth_identities_table :admin_account_identities

      require_relative "vendor/omniauth_oidc"
      omniauth_provider :oidc

      auth_class_eval do
        def route_omniauth!
          id = Config.clover_admin_oidc_provider_id
          if request.path_info.match?(%r{\A/auth/#{UBID.from_uuidish(id)}(?:/callback)?\z}) &&
              (provider = OidcProvider[id])
            request.env["clover.oidc_provider"] = provider
          end

          super
        end

        # OmniAuth uses rack.session, but the admin session uses a separate env key.
        def set_omniauth_session
          rack_session = request.env["rack.session"]
          request.env["rack.session"] = session
          yield
        ensure
          request.env["rack.session"] = rack_session
        end
      end

      login_form_footer do
        footer = super()
        if (provider = OidcProvider[admin_oidc_provider_id])
          uri = URI(provider.url)
          uri.path = ""
          scope.content_security_policy.add_form_action(uri.to_s)
          footer += scope.form({action: "/auth/#{provider.ubid}", method: :post}, button: "Login with #{provider.display_name}")
        end
        footer
      end

      # Admin access is granted only to members of the configured IdP groups,
      # checked before an identity or account is created.
      before_omniauth_callback_route do
        groups = omniauth_info["groups"]
        unless omniauth_email && (Array(groups) & (Config.clover_admin_oidc_groups + Config.clover_admin_oidc_viewer_groups)).any?
          provider = request.env["clover.oidc_provider"]
          Clog.emit("Admin OIDC login rejected", {admin_oidc_login_rejected: {email: omniauth_email, groups:, groups_claim: provider.groups_claim, group_prefix: provider.group_prefix}})
          set_redirect_error_flash "Your account is not allowed to access the admin site"
          redirect "/login"
        end
      end

      omniauth_failure_redirect "/login"
      omniauth_on_failure do
        Clog.emit("Admin OIDC login failed", {admin_oidc_login_failed: {omniauth_error_type:, omniauth_error: omniauth_error.message}})
        super()
      end

      # Accounts created by OIDC login have no password, and must not be able
      # to set one, as password logins skip the IdP group checks.
      change_password_requires_password? true

      after_login do
        if omniauth_auth && (Array(omniauth_info["groups"]) & Config.clover_admin_oidc_groups).empty?
          session["admin_viewer"] = true
        end
      end
    end
    # simplecov:enable

    # simplecov:disable
    unless skip_webauthn_requirement
      login_redirect do
        if admin_oidc_provider_id && authenticated_by.include?("omniauth")
          "/"
        else
          uses_two_factor_authentication? ? "/webauthn-auth" : "/webauthn-setup"
        end
      end
      # simplecov:enable

      remove_webauthn_key do |webauthn_id|
        @_webauthn_credential_id = webauthn_id
        super(webauthn_id)
      end

      add_webauthn_credential do |webauthn_credential|
        @_webauthn_credential_id = webauthn_credential.id
        super(webauthn_credential)
      end
    end

    audit_log_metadata do |action|
      hash = {}

      if (ip = request.ip || session[:ip])
        hash["ip"] = ip
      end

      case action
      when :two_factor_authentication
        webauthn_credential_id = authenticated_webauthn_id
      when :webauthn_setup, :webauthn_remove
        webauthn_credential_id = @_webauthn_credential_id
      when :close_account
        if (closer = session[:closer])
          hash["closer"] = closer
        end
      end

      if webauthn_credential_id
        hash["token"] = webauthn_credential_id[0...8]
      end

      hash
    end

    check_csrf? false
    require_bcrypt? false
    skip_status_checks? true
    title_instance_variable :@page_title
    argon2_secret OpenSSL::HMAC.digest("SHA256", Config.clover_session_secret, "admin-argon2-secret")
    hmac_secret OpenSSL::HMAC.digest("SHA512", Config.clover_session_secret, "admin-rodauth-hmac-secret")
    function_name(&{
      rodauth_get_salt: :rodauth_admin_get_salt,
      rodauth_valid_password_hash: :rodauth_admin_valid_password_hash,
    }.to_proc)

    close_account_redirect "/login"
    before_close_account do
      login = account[:login]
      closer = session[:closer] || login
      Clog.emit("Admin account closed", {admin_account_closed: {account_closed: login, closer:}})
    end

    password_minimum_length 16
    password_maximum_bytes 72
    password_meets_requirements? do |password|
      super(password) && password.match?(/[a-z]/) && password.match?(/[A-Z]/) && password.match?(/[0-9]/)
    end
  end

  ObjectAction = Data.define(:label, :flash, :params, :type, :action, :pass_request, :allow_if) do
    def self.define(label, flash: nil, params: {}, type: :normal, pass_request: false, allow_if: nil, &action)
      new(label, flash, params.dup.freeze, type, action, pass_request, allow_if)
    end

    def call(...)
      action.call(...)
    end

    def allow?(obj)
      allow_if.nil? || allow_if.call(obj)
    end
  end

  class ObjectModelDSL
    def initialize(model, &)
      @model = model
      instance_exec(&)
    end

    def action(action, label, &)
      ObjectActionDSL.new(@model.name, action, label, &)
    end
  end

  class ObjectActionDSL
    def initialize(class_name, action, label, &)
      @opts = {params: {}}
      @block = nil
      instance_exec(&)
      (OBJECT_ACTIONS[class_name] ||= {})[action] = ObjectAction.define(label, **@opts, &@block)
    end

    def run(&block)
      @block = block
    end

    def flash(notice)
      @opts[:flash] = notice
    end

    def param(name, **opts)
      @opts[:params][name] = opts
    end

    def type(type)
      @opts[:type] = type
    end

    def pass_request!
      @opts[:pass_request] = true
    end

    def allow_if(&block)
      @opts[:allow_if] = block
    end
  end

  OBJECT_ACTIONS = {}

  MAX_PAGE_SNOOZE_MINUTES = 2 * 24 * 60

  INVOICE_STATUSES = %w[unpaid paid fraud doubtful waiting_transfer below_minimum_threshold].freeze

  BILLING_COUNTRY_OPTIONS = ISO3166::Country.all.reject { Config.sanctioned_countries.include?(it.alpha2) }.sort_by!(&:common_name).map! { [it.common_name, it.alpha2].freeze }.freeze

  PREPAYMENT_PAYMENT_LINK_ID = "plink_1T1jl7KqCBxw0BKSFG3glmJG"

  Object.new.instance_exec do
    def model(...)
      ObjectModelDSL.new(...)
    end

    model Account do
      action "suspend", "Suspend" do
        flash "Account suspended"
        run(&:suspend)
      end

      action "unsuspend", "Unsuspend" do
        flash "Account unsuspended"
        run(&:unsuspend)
      end

      action "set_project_limit", "Set Project Limit" do
        flash "Set project limit"
        param :project_limit, typecast: :pos_int!, type: "number", attr: {min: 1}
        run do |obj, project_limit|
          obj.update(project_limit:)
        end
      end
    end

    model BillingInfo do
      action "validate-vat", "Validate VAT" do
        flash "ValidateVat prog created"
        run(&:start_validate_vat_strand_if_needed)
      end
    end

    model BootImage do
      action "remove_boot_image", "Remove Boot Image" do
        flash "Boot image removal scheduled"
        run(&:remove_boot_image)
      end

      action "activate_boot_image", "Activate Boot Image" do
        flash "Boot image activated"
        run do |obj|
          obj.update(activated_at: Time.now)
        end
      end

      action "disable_boot_image", "Disable Boot Image" do
        flash "Boot image disabled"
        run do |obj|
          obj.update(activated_at: nil)
        end
      end
    end

    model Cert do
      action "restart", "Restart ACME Order" do
        flash "Restart scheduled for Cert"
        allow_if { Prog::Vnet::CertNexus::ACME_ORDER_LABELS.include?(it.strand&.label) }
        run(&:incr_restarted)
      end
    end

    model DnsZone do
      action "add_record", "Add DNS Record" do
        flash "Added DNS Record"
        param :name, typecast: :nonempty_str!, label: "name (without zone)"
        param :type, typecast: :nonempty_str!
        param :data, typecast: :nonempty_str!
        param :ttl, typecast: :pos_int!, type: :number, attr: {min: 60, max: 3600}, value: 600
        run do |obj, record_name, type, data, ttl|
          record_name += ".#{obj.name}."
          obj.insert_record(record_name:, type:, ttl:, data:)
        end
      end
    end

    model DnsRecord do
      action "delete", "Delete DNS Record" do
        flash "Deleted DNS Record"
        run do |obj|
          dns_zone = DnsZone.with_pk!(obj.dns_zone_id)
          dns_zone.delete_record(record_name: obj.name, type: obj.type, data: obj.data)
        end
      end
    end

    github_page_run = ->(obj) { "http://github.com/#{obj.name}" }

    model GithubInstallation do
      action "github_page", "GitHub Page" do
        type :direct
        run(&github_page_run)
      end

      action "force_stop_resources", "Force Stop Resources" do
        resources = %w[runners repositories active_workflow_runs private_subnets].freeze
        flash "Force stop scheduled for selected resources of GitHub installation"
        param :resources, typecast: [:array!, :nonempty_str], type: :checkboxset, options: resources, value: resources, tag_wrapper: :div, required: nil
        run do |obj, selected|
          DB.transaction do
            GithubRunner.force_stop(obj.runners_dataset.select(:id)) if selected.include?("runners")
            GithubRepository.incr_destroy(obj.repositories_dataset.select(:id)) if selected.include?("repositories")
            GithubActiveWorkflowRun.incr_destroy(obj.active_workflow_runs_dataset.select(:id)) if selected.include?("active_workflow_runs")
            obj.destroy_private_subnets if selected.include?("private_subnets")
          end
        end
      end

      action "move_to_us", "Move to US" do
        flash "Moved GitHub installation to US and scheduled cache resets for its repositories"
        run do |obj|
          DB.transaction do
            obj.update(allocator_preferences: obj.allocator_preferences.merge("location_filter" => [Location::LEASEWEB_WDC02_ID]))
            GithubRepository.incr_reset_blob_storage(obj.repositories_dataset.select(:id))
          end
        end
      end
    end

    model GithubRepository do
      action "github_page", "GitHub Page" do
        type :direct
        run(&github_page_run)
      end

      action "set_extra_cache_storage", "Set Extra Cache Storage" do
        flash "Set extra cache storage"
        param :extra_cache_storage_gib,
          typecast: :pos_int,
          type: "number",
          label: "Extra cache storage (GiB), billed in full",
          placeholder: ->(obj) { "GiB on top of the #{obj.installation.cache_storage_gib} GiB default, blank for none" },
          required: nil,
          value: :extra_cache_storage_gib.to_proc,
          attr: {min: 1}
        run do |obj, extra_cache_storage_gib|
          obj.update_extra_cache_storage_gib(extra_cache_storage_gib)
        end
      end

      action "show_job_log", "Show Job Log" do
        type :content
        param :job_ids, typecast: :nonempty_str!, label: "Job IDs (comma-separated)"
        run do |obj, job_ids|
          client = obj.installation.client
          items = job_ids.split(",").filter_map do |job_id|
            job_id.strip!
            next if job_id.empty?

            unless (id = Integer(job_id, exception: false)) && id.between?(1, 2**63 - 1)
              next "<li>Job #{Erubi.h(job_id)}: invalid job ID</li>"
            end

            begin
              url = client.workflow_run_job_logs(obj.name, id)
              "<li><a href=\"#{Erubi.h(url)}\" target=\"_blank\">Job #{id}: Show Log</a></li>"
            rescue Octokit::Error => e
              "<li>Job #{id}: #{e.class}: #{Erubi.h(e.message)}</li>"
            end
          end
          "<ol>#{items.join}</ol>"
        end
      end
    end

    model GithubRunner do
      action "provision", "Provision Spare Runner" do
        flash "Spare runner provisioned"
        type :form
        run(&:provision_spare_runner)
      end

      action "destroy", "Destroy Runner" do
        flash "Destroy scheduled for GithubRunner"
        allow_if(&:spare_runner_provisioned_set?)
        run(&:incr_destroy)
      end
    end

    model Invoice do
      action "download_pdf", "Download PDF" do
        type :direct
        run do |obj|
          obj.generate_download_link
        end
      end

      action "regenerate_pdf", "Regenerate PDF" do
        flash "Invoice PDF regenerated"
        run do |obj|
          obj.delete_pdf
          obj.persist(obj.generate_pdf)
        end
      end

      action "charge", "Charge" do
        flash "Invoice charged"
        pass_request!
        allow_if { it.status == "unpaid" }
        run do |obj, request:|
          unless obj.charge
            request.scope.flash["error"] = "Invoice couldn't be charged"
            request.redirect("/model/Invoice/#{obj.ubid}")
          end
        end
      end

      action "send_final_reminder", "Send Final Reminder" do
        pass_request!
        allow_if { it.status == "unpaid" && !it.content["final_reminder_deadline"] }
        run do |obj, request:|
          Prog::UnpaidInvoiceSuspension.assemble(obj)
          scope = request.scope
          Clog.emit("Invoice final reminder sent", {invoice_final_reminder_sent: {ubid: obj.ubid, admin: scope.rodauth.account_from_session[:login]}})
          scope.flash["notice"] = "Final reminder sent for #{obj.invoice_number}"
          request.redirect("/unpaid-invoices?month=#{obj.begin_time.utc.strftime("%Y-%m")}")
        end
      end

      action "reissue", "Reissue" do
        type :content
        pass_request!
        allow_if(&:reissuable?)
        humanized_cents = ->(obj, cents) { "%0.02f %s" % [(cents / 100.0), obj.charge_currency.upcase] }
        run do |obj, request:|
          scope = request.scope
          if request.post?
            begin
              refund = obj.reissue
            rescue Invoice::ReissueError, Stripe::InvalidRequestError => e
              scope.flash["error"] = e.message
            else
              Clog.emit("Invoice reissued", {invoice_reissued: {ubid: obj.ubid, refund:, admin: scope.rodauth.account_from_session[:login]}})
              scope.flash["notice"] = refund ? "Invoice reissued and #{humanized_cents.call(obj, refund["amount_cents"])} refunded" : "Invoice reissued"
            end
            request.redirect("/model/Invoice/#{obj.ubid}")
          end

          begin
            new_content = obj.reissue_content
          rescue Invoice::ReissueError => e
            "<p>#{Erubi.h(e.message)}</p>"
          else
            old_billing_info = obj.content["billing_info"] || {}
            rows = new_content["billing_info"].map do |key, value|
              {"Field" => key, "Current" => old_billing_info[key], "Reissued" => value}
            end
            rows << {"Field" => "Issuer", "Current" => obj.content.dig("issuer_info", "name"), "Reissued" => new_content.dig("issuer_info", "name")}
            rows << {"Field" => "vat_info", "Current" => obj.content["vat_info"].to_json, "Reissued" => new_content["vat_info"].to_json}
            rows << {"Field" => "Total", "Current" => obj.total_humanized, "Reissued" => obj.total_humanized(cost: new_content["cost"])}
            rows << {"Field" => "Refund", "Current" => nil, "Reissued" => humanized_cents.call(obj, obj.reissue_refund_cents(new_content))}
            scope.part("components/table", title: "Reissue #{obj.invoice_number}", table_class: "invoice-reissue-table", data: rows, use_admin_label: false) <<
              scope.form({method: :post}, button: "Reissue")
          end
        end
      end

      action "update_status", "Update Status" do
        flash "Invoice status updated"
        param :status, typecast: :nonempty_str!, type: "select", options: INVOICE_STATUSES, value: :status.to_proc
        run do |obj, status|
          obj.update(status:)
        end
      end
    end

    model MinioCluster do
      action "recreate_server_vm", "Recreate Server VM" do
        flash "VM recreation scheduled for MinioServer"
        pass_request!
        options = ->(obj) { obj.servers(eager: :cluster).map { ["#{it.hostname} (#{it.ubid})", it.ubid] } }
        param(:minio_server, typecast: :ubid_uuid!, type: "select", add_blank: true, required: true, options:)
        param(:minio_server_confirmation, typecast: :ubid_uuid!, type: "select", add_blank: true, required: true, options:)
        param(:boot_image, typecast: :nonempty_str, type: "select", add_blank: "keep the current image", required: nil, options: Prog::Minio::RecreateVm::BOOT_IMAGES)
        run do |obj, minio_server_id, minio_server_confirmation_id, boot_image, request:|
          fail CloverError.new(400, "InvalidRequest", "Minio server confirmation does not match") unless minio_server_id == minio_server_confirmation_id
          Prog::Minio::RecreateVm.assemble(obj.servers_dataset.with_pk!(minio_server_id).id, boot_image:)
        rescue RuntimeError, Excon::Error => e
          request.scope.flash["error"] = e.message
          request.redirect("/model/MinioCluster/#{obj.ubid}")
        end
      end
    end

    model OidcProvider do
      action "add_allowed_domain", "Add Allowed Domain" do
        flash "Added allowed domain"
        param :domain, typecast: :nonempty_str!
        run do |obj, domain|
          obj.add_allowed_domain(domain)
        end
      end

      action "add_locked_domain", "Add Locked Domain" do
        flash "Added locked domain"
        param :domain, typecast: :nonempty_str!
        run do |obj, domain|
          obj.add_locked_domain(domain:)
        end
      end

      action "remove_allowed_domain", "Remove Allowed Domain" do
        flash "Removed allowed domain"
        param :domain, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options: ->(obj) { obj.allowed_domains }
        run do |obj, domain|
          obj.remove_allowed_domain(domain)
        end
      end

      action "remove_locked_domain", "Remove Locked Domain" do
        flash "Removed locked domain"
        param :domain, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options: ->(obj) { obj.locked_domains_dataset.select_order_map(:domain) }
        run do |obj, domain|
          obj.remove_locked_domain(domain)
        end
      end
    end

    model Page do
      action "resolve", "Resolve" do
        flash "Resolve scheduled for Page"
        run do
          it.unsnooze
          it.incr_resolve
        end
      end

      action "retrigger", "Retrigger" do
        flash "Retrigger scheduled for Page"
        run(&:incr_retrigger)
      end

      action "snooze", "Snooze" do
        flash "Page snoozed"
        pass_request!
        param :minutes, typecast: :pos_int!, type: "number", attr: {min: 1, max: MAX_PAGE_SNOOZE_MINUTES}
        param :note, typecast: :nonempty_str!
        allow_if { !it.resolved_at }
        run do |obj, minutes, note, request:|
          minutes = minutes.clamp(1, MAX_PAGE_SNOOZE_MINUTES)
          PageSnooze.create(page_id: obj.id, snooze_until: Time.now + minutes * 60,
            snoozed_by: request.scope.rodauth.account_from_session[:login], note:)
        end
      end

      action "unsnooze", "Unsnooze" do
        flash "Page unsnoozed"
        type :form
        run(&:unsnooze)
      end
    end

    model PostgresResource do
      action "restart", "Restart" do
        flash "Restart scheduled for PostgresResource"
        run do |obj|
          obj.server_incr("restart")
        end
      end

      action "set_image_family", "Set image family" do
        flash "Image family update scheduled"
        param :image_family,
          typecast: :str!,
          type: "select",
          options: Option::POSTGRES_IMAGE_FAMILIES
        run do |obj, image_family|
          if (rep = obj.representative_server) && rep.version != obj.target_version
            fail CloverError.new(400, "InvalidRequest", "Cannot change image family while a version upgrade is in progress")
          end
          obj.update(target_image_family: image_family)
        end
      end
    end

    model PostgresServer do
      action "recycle", "Recycle" do
        flash "Recycle scheduled for PostgresServer"
        run(&:incr_recycle)
      end
    end

    model Project do
      action "add_credit", "Add credit" do
        flash "Added credit"
        param :name, typecast: :nonempty_str!, required: true
        param :credit, typecast: :float!, type: "number", attr: {min: 0.01, max: 10**6, step: 0.01}, required: true
        run do |obj, name, amount|
          now = Time.now.utc
          obj.add_active_resource_credit(name:, amount:, active_from: Time.utc(now.year, now.month))
        end
      end

      action "set_feature_flag", "Set Feature Flag" do
        flash "Set feature flag"
        param :name,
          typecast: :str!,
          type: "select",
          add_blank: true,
          options: Project.instance_methods.grep(/\Aset_ff_/).map! { it[7...] }.sort!
        param :value,
          typecast: :nonempty_str,
          placeholder: "JSON",
          required: nil
        run do |obj, name, value|
          begin
            value = JSON.parse(value) if value
          rescue JSON::ParserError
            fail CloverError.new(400, "InvalidRequest", "invalid JSON for feature flag value")
          end
          obj.send("set_ff_#{name}", value)
        end
      end

      action "set_quota", "Set Quota" do
        flash "Set quota"
        param :resource_type,
          typecast: :str!,
          type: "select",
          add_blank: true,
          options: ProjectQuota.default_quotas.keys
        param :value,
          typecast: :int,
          type: "number",
          placeholder: "blank to reset to default",
          required: nil
        run do |obj, resource_type, value|
          quota_id = ProjectQuota.default_quotas[resource_type]["id"]
          if (existing_quota = obj.quotas_dataset.first(quota_id:))
            if value
              existing_quota.update(value:)
            else
              existing_quota.destroy
            end
          elsif value
            obj.add_quota(quota_id:, value:)
          end
        end
      end

      action "update_billing_info", "Update Billing Info" do
        flash "Billing info updated"
        allow_if { Config.stripe_secret_key }
        stripe_value = lambda do |field|
          ->(obj) { (obj.billing_info&.stripe_data || {})[field] }
        end
        param :name, typecast: :nonempty_str!, label: "Billing Name", value: stripe_value["name"]
        param :email, typecast: :nonempty_str!, label: "Billing Email", value: stripe_value["email"]
        param :country, typecast: :nonempty_str!, label: "Country", type: "select", add_blank: true, options: BILLING_COUNTRY_OPTIONS, value: stripe_value["country"]
        param :state, typecast: :nonempty_str, label: "State", required: nil, value: stripe_value["state"]
        param :city, typecast: :nonempty_str, label: "City", required: nil, value: stripe_value["city"]
        param :postal_code, typecast: :nonempty_str, label: "Postal Code", required: nil, value: stripe_value["postal_code"]
        param :address, typecast: :nonempty_str!, label: "Address", value: stripe_value["address"]
        param :tax_id, typecast: :str, label: "Tax ID", required: nil, value: stripe_value["tax_id"]
        param :company_name, typecast: :str, label: "Company Name", required: nil, value: stripe_value["company_name"]
        param :note, typecast: :str, label: "Note", required: nil, value: stripe_value["note"]
        run do |obj, name, email, country, state, city, postal_code, address, tax_id, company_name, note|
          BillingInfo.update_or_create_stripe_customer(obj, name:, email:, country:, state:, city:, postal_code:, address:, tax_id:, company_name:, note:)
        rescue Stripe::InvalidRequestError => e
          fail CloverError.new(400, "StripeError", e.message)
        end
      end

      action "charge_card", "Charge Card" do
        flash "Charged card and added prepaid credit"
        pass_request!
        allow_if { Config.stripe_secret_key && !it.payment_methods_dataset.empty? }
        min_amount = Config.minimum_invoice_charge_threshold
        param :amount, typecast: :float!, type: "number", attr: {min: min_amount, step: 0.01}, value: ->(obj) { obj.current_invoice.cost.round(2) }
        run do |obj, amount, request:|
          amount = amount.round(2)
          fail CloverError.new(400, "InvalidRequest", "Amount must be at least #{min_amount}") if amount < min_amount

          billing_info = obj.billing_info
          begin
            payment_intent = StripeClient.payment_intents.create({
              amount: (amount * 100).round,
              currency: "usd",
              confirm: true,
              off_session: true,
              customer: billing_info.stripe_id,
              payment_method: billing_info.payment_methods_dataset.get(:stripe_id),
            })
          rescue Stripe::CardError, Stripe::InvalidRequestError => e
            error = "Charge failed: #{e.message}"
          else
            unless payment_intent.status == "succeeded"
              error = "Payment intent #{payment_intent.id} has status #{payment_intent.status}"
            end
          end

          if error
            request.scope.flash["error"] = error
            request.redirect("/model/Project/#{obj.ubid}")
          end

          Clog.emit("Project card charged", {project_card_charged: {ubid: obj.ubid, amount:, intent_id: payment_intent.id, admin: request.scope.rodauth.account_from_session[:login]}})

          now = Time.now.utc
          DB.transaction do
            obj.add_active_resource_credit(name: "Prepaid Credit", amount:, active_from: Time.utc(now.year, now.month))
            obj.verify_by_payment(amount)
          end
        end
      end
    end

    [ResourceCredit, ResourceDiscount].each do |klass|
      model klass do
        action "update_name", "Update Name" do
          flash "Updated name"
          param :name, typecast: :nonempty_str!, value: :name.to_proc
          run do |obj, name|
            obj.update(name:)
          end
        end
      end
    end

    model Strand do
      action "subject", "Subject" do
        type :direct
        run do |obj|
          "/model/#{obj.subject.class}/#{obj.subject.ubid}"
        end
      end

      action "schedule", "Schedule Strand to Run Immediately" do
        flash "Scheduled strand to run immediately"
        type :form
        run do |obj|
          obj.this.update(schedule: Sequel::CURRENT_TIMESTAMP)
        end
      end

      action "extend", "Extend Schedule" do
        flash "Extended schedule"
        param :minutes, typecast: :pos_int!, type: "number", attr: {min: 1, max: 1440}
        run do |obj, minutes|
          obj.this.update(schedule: Sequel.date_add(:schedule, minutes:))
        end
      end

      action "incr_semaphore", "Increment Semaphore" do
        flash "Incremented semaphore"
        options = ->(obj) do
          subject_class = obj.subject.class
          subject_class.respond_to?(:semaphore_names) ? subject_class.semaphore_names.map(&:name).sort! : [].freeze
        end
        param(:name, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options:)
        param(:name_confirmation, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options:)
        run do |obj, name, name_confirmation|
          fail CloverError.new(400, "InvalidRequest", "Semaphore name confirmation does not match") unless name == name_confirmation
          Semaphore.incr(obj.id, name)
        end
      end

      action "decr_semaphore", "Decrement Semaphore" do
        flash "Decremented semaphore"
        options = ->(obj) { obj.semaphores.map(&:name).sort!.uniq }
        param(:name, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options:)
        param(:name_confirmation, typecast: :nonempty_str!, type: "select", add_blank: true, required: true, options:)
        run do |obj, name, name_confirmation|
          fail CloverError.new(400, "InvalidRequest", "Semaphore name confirmation does not match") unless name == name_confirmation
          Semaphore.where(strand_id: obj.id, name:).delete
        end
      end
    end

    model Vm do
      action "restart", "Restart" do
        flash "Restart scheduled for Vm"
        run(&:incr_restart)
      end

      action "stop", "Stop" do
        flash "Stop scheduled for Vm"
        run do |obj|
          DB.transaction do
            obj.incr_admin_stop
            obj.incr_stop
          end
        end
      end

      action "prepare_to_move", "Prepare to Move" do
        flash "Prepare to move scheduled for Vm"
        run do |obj|
          fail CloverError.new(400, "InvalidRequest", "Prepare to move is only supported for metal Vms") unless obj.location.metal?
          DB.transaction do
            obj.incr_prepare_to_move
            obj.incr_stop
          end
        end
      end

      action "move", "Move to Host" do
        flash "Vm move scheduled"
        pass_request!
        param :vm_host_id,
          typecast: :ubid_uuid!,
          type: "select",
          add_blank: true,
          required: true,
          options: ->(obj) { VmHost.where(location_id: obj.location_id).select_order_map(:id).map { UBID.to_ubid(it) } }
        run do |obj, vm_host_id, request:|
          Prog::Vm::Metal::MoveVm.assemble(obj, VmHost.with_pk!(vm_host_id))
        rescue RuntimeError => e
          request.scope.flash["error"] = e.message
          request.redirect("/model/Vm/#{obj.ubid}")
        end
      end

      action "serial_log", "Serial Log" do
        type :content
        pass_request!
        allow_if { it.allocated_at }
        run do |obj, request:|
          if request.post?
            Prog::Vm::RunCommandNexus.assemble(vm_id: obj.id, command: "fetch_serial_log")
            request.redirect(request.path)
          end

          rc = obj.most_recent_serial_log || Prog::Vm::RunCommandNexus.assemble(vm_id: obj.id, command: "fetch_serial_log").subject
          if rc.status == "created"
            "<p>Fetching serial console log, reload the page to check the result.</p>"
          else
            content = request.scope.form({action: request.path, method: :post}, button: "Fetch Latest")
            content << if rc.status == "failed"
              "<p>Failed to fetch serial console log at #{rc.run_at.utc.strftime("%F %T UTC")}.</p>"
            else
              "<p>Fetched at #{rc.run_at.utc.strftime("%F %T UTC")}</p><pre id=\"serial-log\">#{Erubi.h(rc.output_without_terminal_escape_codes)}</pre>"
            end
          end
        end
      end
    end

    model VmHost do
      action "accept", "Move to Accepting" do
        flash "Host allocation state changed to accepting"
        allow_if { it.allocation_state != "accepting" }
        run do |obj|
          obj.update(allocation_state: "accepting")
        end
      end

      action "drain", "Move to Draining" do
        flash "Host allocation state changed to draining"
        allow_if { it.allocation_state != "draining" }
        run do |obj|
          obj.update(allocation_state: "draining")
        end
      end

      action "reset", "Hardware Reset" do
        flash "Hardware reset scheduled for VmHost"
        allow_if { it.provider_api? }
        run(&:incr_hardware_reset)
      end

      action "reboot", "Reboot" do
        flash "Reboot scheduled for VmHost"
        run(&:incr_reboot)
      end

      action "power_on", "Power On" do
        flash "Power on requested for VmHost"
        allow_if { it.provider_api? }
        run(&:power_on)
      end

      action "enable_rescue", "Enable Rescue" do
        flash "Rescue system enabled for the next boot of VmHost"
        allow_if { it.provider_name == HostProvider::HETZNER_PROVIDER_NAME }
        param :hetzner_ssh_public_key,
          typecast: :nonempty_str!,
          type: "select",
          label: "SSH key",
          add_blank: true,
          options: ->(obj) { obj.provider.api.ssh_keys.map { ["#{it["name"]} (#{it["fingerprint"]})", it["data"]] } }
        run do |obj, hetzner_ssh_public_key|
          obj.provider.api.enable_rescue(hetzner_ssh_public_key:)
        end
      end

      action "power_status", "Power Status" do
        type :content
        allow_if { it.provider_api? }
        run do |obj|
          "Power status: #{Erubi.h(obj.power_status)}"
        end
      end

      action "reinstall_os", "Reinstall OS" do
        flash "OS reinstall scheduled for VmHost"
        pass_request!
        allow_if { it.provider_name == HostProvider::HETZNER_PROVIDER_NAME }
        param :confirmation, typecast: :nonempty_str!, required: true,
          label: "Host UBID or IP address (ALL DISKS ON THIS HOST WILL BE WIPED)"
        param :os_image, typecast: :nonempty_str, required: nil, label: "OS image",
          placeholder: "blank for the default image"
        run do |obj, confirmation, os_image, request:|
          fail CloverError.new(400, "InvalidRequest", "Confirmation does not match the host UBID or IP address") unless [obj.ubid, obj.sshable.host].include?(confirmation)
          vm_ubids = obj.active_vms_dataset.select_order_map(:id).map { UBID.to_ubid(it) }
          fail CloverError.new(400, "InvalidRequest", "Host has #{vm_ubids.size} active VM(s): #{vm_ubids.join(", ")}") unless vm_ubids.empty?
          DB.transaction do
            updated = Strand.where(id: obj.id, prog: "Vm::HostNexus", label: %w[wait unavailable]) { lease < Sequel::CURRENT_TIMESTAMP }
              .update(stack: Sequel.pg_jsonb_op(:stack).set(["-1", "install_os"], Sequel.pg_jsonb_wrap(os_image || true)))
            fail CloverError.new(400, "InvalidRequest", "Host strand is at #{obj.strand.label} or running; retry when it is idle at wait or unavailable") if updated.zero?
            obj.update(allocation_state: "draining")
            obj.incr_reinstall_os
          end
          Clog.emit("VmHost OS reinstall requested", {vm_host_os_reinstall_requested: {ubid: obj.ubid, os_image:, admin: request.scope.rodauth.account_from_session[:login]}})
        end
      end

      action "provision_spare_runners", "Provision Spare Runners" do
        type :form
        flash "Spare runners provisioned for GitHub runners on this host"
        run do |obj|
          DB.ignore_duplicate_queries do
            GithubRunner.where(vm_id: obj.vms_dataset.select(:id)).eager(:semaphores, installation: :project).all(&:provision_spare_runner)
          end
        end
      end

      action "move_location", "Move to Location" do
        flash "Location updated and missing boot image downloads started"
        param :location,
          typecast: :ubid_uuid!,
          type: "select",
          add_blank: true,
          required: true,
          options: Location
            .where(project_id: nil, provider: %w[hetzner leaseweb].freeze)
            .or(id: Location::GITHUB_RUNNERS_ID)
            .select_order_map([:display_name, :id])
            .each { it[1] = UBID.to_ubid(it[1]) }
        run do |obj, target_location_id|
          obj.move_to_location(target_location_id)
        end
      end

      action "force_create_vm", "Force Create VM" do
        flash "VM creation scheduled"
        param :project_id, typecast: :ubid_uuid!, required: true, placeholder: "Project UBID"
        param :public_key, typecast: :nonempty_str!, required: true
        param :name, typecast: :nonempty_str, required: nil, placeholder: "auto-generated if blank"
        param :size, typecast: :nonempty_str!,
          type: "select",
          required: true,
          options: ->(obj) do
            Option::VmSizes.select { it.arch == obj.arch && (it.family == obj.family || (it.family == "burstable" && obj.accepts_slices)) }.map(&:name).uniq
          end
        param :boot_image,
          typecast: :nonempty_str!,
          type: "select",
          required: true,
          options: ->(obj) do
            obj.boot_images_dataset.exclude(activated_at: nil).distinct.select_order_map(:name)
          end
        param :storage_size_gib,
          typecast: :pos_int,
          type: "number",
          required: nil,
          attr: {min: 1},
          placeholder: "blank for VM size default"
        run do |obj, project_id, public_key, name, size, boot_image, storage_size_gib|
          storage_volumes = [{size_gib: storage_size_gib}] if storage_size_gib
          Prog::Vm::Nexus.assemble(public_key, project_id, name:, size:, boot_image:, storage_volumes:,
            location_id: obj.location_id, arch: obj.arch, force_host_id: obj.id, enable_ip4: true)
        end
      end

      action "download_boot_image", "Download Boot Image" do
        flash "Boot image download scheduled"
        param :image_name,
          typecast: :nonempty_str!,
          type: "select",
          add_blank: true,
          required: true,
          options: ->(obj) { Prog::DownloadBootImage::BOOT_IMAGE_SHA256.select { |_, versions_per_arch| versions_per_arch.key?(obj.arch) }.keys }
        param :version,
          typecast: :nonempty_str,
          required: nil,
          placeholder: "blank for latest version"
        run do |obj, image_name, version|
          if version && !Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig(image_name, obj.arch, version)
            fail CloverError.new(400, "InvalidRequest", "invalid version for boot image")
          end
          obj.download_boot_image(image_name, version:)
        end
      end
    end
  end

  OBJECT_ACTIONS.freeze.each_value(&:freeze)

  SEARCH_QUERIES = {
    "Account" => [:email, :name],
    "BillingInfo" => [:stripe_id],
    "GithubInstallation" => [:name],
    "GithubRepository" => [:name],
    "Invoice" => [:invoice_number],
    "KubernetesCluster" => [:name],
    "PostgresResource" => [:name],
    "Vm" => [:name],
    "VmHost" => [Sequel[:sshable][:host], Sequel[:host_provider][:server_identifier]],
  }.freeze
  SEARCH_QUERIES.each_value(&:freeze)
  SEARCH_DATASETS = {
    "VmHost" => VmHost.dataset
      .left_join(:sshable, id: :id)
      .left_join(:host_provider, id: :id)
      .select_all(:vm_host),
  }.freeze
  SEARCH_PREFIXES = SEARCH_QUERIES.map { "#{Object.const_get(it[0]).ubid_type} (#{it[0]})" }.join(", ").freeze

  OBJECTS_WITH_UI = {
    "Vm" => lambda { |vm| "project/#{vm.project.ubid}/location/#{vm.location.display_name}/vm/#{vm.ubid}/overview" },
    "PostgresResource" => lambda { |pg| "project/#{pg.project.ubid}/location/#{pg.location.display_name}/postgres/#{pg.name}/overview" },
  }.freeze

  OBJECTS_WITH_EXTRAS = Dir["views/admin/extras/*.erb"]
    .map { File.basename(it, ".erb") }
    .each_with_object({}) { |name, h| h[name] = true }
    .freeze

  OBJECT_ASSOC_TABLE_PARAMS = {
    ["GithubInstallation", :runners] => "installation",
    ["GithubInstallation", :repositories] => "installation",
    ["GithubRepository", :runners] => "repository",
    ["Project", :vms] => "project",
    ["Project", :postgres_resources] => "project",
    ["Project", :kubernetes_clusters] => "project",
    ["Project", :invoices] => "project",
    ["PostgresResource", :servers] => "resource",
    ["Strand", :children] => "parent",
    ["VmHost", :boot_images] => "vm_host",
    ["VmHost", :vms] => "vm_host",
  }.freeze

  ROLLOUT_START_PROGS = %w[
    RolloutBootImage
    RolloutRhizome
    RolloutSemaphore
  ].freeze
  ROLLOUT_PROGS = [*ROLLOUT_START_PROGS, "RolloutPatch", "RolloutSshdConfig", "RolloutSystemdUnitDirRepair"].freeze

  LOCAL_E2E_PROGS = Prog::Test::LocalE2eLoop::ALLOWED_PROGS
  LOCAL_E2E_PROVIDERS = %w[
    aws
    metal
  ].freeze

  SETUP_VM_HOST_PROVIDERS = [*HostProvider::API_PROVIDER_NAMES, HostProvider::BACLOUD_PROVIDER_NAME, HostProvider::SERVERNET_PROVIDER_NAME].freeze
  SETUP_VM_HOST_CUSTOM_KERNELS = Prog::Vm::HostNexus::CUSTOM_KERNELS.keys.map(&:last).uniq.freeze

  plugin :autoforme do
    # simplecov:disable
    register_by_name if Config.development?
    # simplecov:enable

    framework = self

    pagination_strategy :filter
    order [:id]
    supported_actions [:browse, :search]
    form_options(wrapper: :div)

    link = lambda do |obj, label: "admin_label"|
      return "" unless obj

      "<a href=\"/model/#{obj.class}/#{obj.ubid}\">#{Erubi.h(obj.send(label))}</a>"
    end

    node_storage = lambda do |obj|
      if obj.target_node_storage_size_gib
        obj.target_node_storage_size_gib.to_s
      else
        vm_size = Option::VmSizes.find { it.name == obj.target_node_size }
        "#{vm_size.storage_size_options.first} (default)"
      end
    end

    show_html do |obj, column|
      case column
      when :name, :ubid, :invoice_number
        link.call(obj, label: column)
      when :project, :location, :vm_host, :billing_info, :resource, :parent, :installation
        link.call(obj.send(column))
      when :vm
        link.call(obj.send(column), label: :ubid)
      when :subtotal, :cost
        "$%0.02f" % (obj.send(column) || 0)
      when :target_node_storage_size_gib
        node_storage.call(obj)
      when :nodepools
        lines = obj.nodepools.map do |np|
          "#{Erubi.h(np.name)}: #{np.node_count} x #{np.target_node_size}, #{node_storage.call(np)} GiB, #{np.version}"
        end
        "<details><summary>#{lines.size} nodepools</summary>#{lines.join("<br>")}</details>"
      end
    end

    column_grep = lambda do |ds, column, value|
      ds.where(Sequel.cast(column, :text).ilike("%#{ds.escape_like(value)}%"))
    end

    ubid_uuid_grep = lambda do |ds, column, value|
      uuid = if UBID_REGEXP.match?(value)
        UBID.to_uuid(value)
      elsif UUID_REGEXP.match?(value)
        value
      end
      ds.where(column => uuid)
    end

    column_search_filter do |model, ds, column, value|
      case column
      when :created_at
        column_grep.call(ds, :created_at, value)
      when :project
        ubid_uuid_grep.call(ds, :project_id, value)
      when :vm_host
        ubid_uuid_grep.call(ds, :vm_host_id, value)
      end
    end

    ubid_input = lambda do |name|
      {type: "text", placeholder: "#{name} UBID/UUID", maxlength: 36, minlength: 26}
    end

    model Firewall do
      eager [:project, :location]
      columns [:name, :project, :location, :description]
    end

    model Account do
      order [Sequel.desc(Sequel[:accounts][:created_at]), Sequel.desc(Sequel[:accounts][:id])]
      eager_graph [:identities]
      columns [:name, :email, :status_id, :provider_names, :created_at, :suspended_at]
      column_options email: {type: "text"},
        status_id: {type: "select", options: {Unverified: 1, Verified: 2, Closed: 3}, add_blank: true},
        provider_names: {label: "Providers", type: "select", options: ["google", "github"], add_blank: true},
        created_at: {type: "text"},
        suspended_at: {label: "Suspended", type: "boolean", value: nil}

      column_search_filter do |ds, column, value|
        case column
        when :provider_names
          ds.where(provider: value)
        when :created_at
          column_grep.call(ds, Sequel[:accounts][:created_at], value)
        when :suspended_at
          ds.send((value == "t") ? :exclude : :where, suspended_at: nil)
        end
      end
    end

    model BillingInfo do
      order [Sequel.desc(Sequel[:billing_info][:created_at]), Sequel.desc(Sequel[:billing_info][:id])]
      eager_graph [:project]
      columns do |type_symbol, request|
        cs = [:stripe_id, :project, :valid_vat, :created_at]
        cs.prepend(:ubid) unless type_symbol == :search_form
        cs
      end
      column_options project: ubid_input.call("Project"),
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :project
          ubid_uuid_grep.call(ds, Sequel[:project][:id], value)
        when :created_at
          column_grep.call(ds, Sequel[:billing_info][:created_at], value)
        end
      end
    end

    model GithubInstallation do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      columns [:name, :installation_id, :type, :cache_enabled, :premium_runner_enabled?, :created_at, :allocator_preferences]

      column_options type: {type: "select", options: ["Organization", "User"], add_blank: true},
        premium_runner_enabled?: {label: "Premium enabled", type: "boolean", value: nil},
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :premium_runner_enabled?
          family_filter = Sequel.pg_jsonb(:allocator_preferences).get("family_filter")
          cond = family_filter.contains(["premium"])
          if value == "t"
            ds.where(cond)
          else
            ds.where(~cond | {family_filter => nil})
          end
        when :allocator_preferences, :created_at
          column_grep.call(ds, column, value)
        end
      end
    end

    model GithubRepository do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager [:installation]
      columns do |type_symbol, request|
        if type_symbol == :search_form
          [:installation, :name, :created_at]
        else
          [:name, :created_at, :last_job_at]
        end
      end
      column_options installation: ubid_input.call("Installation"),
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :installation
          ubid_uuid_grep.call(ds, :installation_id, value)
        else
          framework
        end
      end
    end

    model GithubRunner do
      order [Sequel.desc(:created_at), Sequel.desc(Sequel[:github_runner][:id])]
      eager_graph [:strand]
      eager [:installation]
      columns do |type_symbol, request|
        cs = [:repository_name, :label, :strand_label, :created_at]
        cs.prepend(:repository, :installation) if type_symbol == :search_form
        cs.prepend(:ubid) unless type_symbol == :search_form
        cs
      end

      column_options strand_label: {type: "text"},
        created_at: {type: "text"},
        installation: ubid_input.call("Installation"),
        repository: ubid_input.call("Repository")

      column_search_filter do |ds, column, value|
        case column
        when :strand_label
          column_grep.call(ds, Sequel[:strand][:label], value)
        when :installation, :repository
          ubid_uuid_grep.call(ds, :"#{column}_id", value)
        else
          framework
        end
      end
    end

    model Invoice do
      order [Sequel.desc(:invoice_number), Sequel.desc(Sequel[:invoice][:id])]
      eager_graph [:project]
      columns do |type_symbol, request|
        if type_symbol == :search_form
          [:invoice_number, :project, :status]
        else
          [:invoice_number, :project, :status, :subtotal, :cost]
        end
      end
      column_options status: {type: "select", options: INVOICE_STATUSES, add_blank: true},
        project: ubid_input.call("Project")

      column_search_filter do |ds, column, value|
        case column
        when :project
          ubid_uuid_grep.call(ds, Sequel[:project][:id], value)
        end
      end
    end

    model KubernetesCluster do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager [:location, :project]
      columns do |type_symbol, request|
        if type_symbol == :search_form
          [:name, :project, :location, :version]
        else
          [:name, :project, :location, :version, :cp_node_count, :target_node_size, :target_node_storage_size_gib, :created_at, :nodepools]
        end
      end
      column_options version: {type: "select", options: Option.kubernetes_versions, add_blank: true},
        target_node_size: {label: "Node size"},
        target_node_storage_size_gib: {label: "Storage (GiB)"},
        project: ubid_input.call("Project")
    end

    model PaymentMethod do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager [:billing_info]
      columns do |type_symbol, request|
        if type_symbol == :search_form
          [:stripe_id, :fraud, :created_at]
        else
          [:ubid, :stripe_id, :billing_info, :fraud, :created_at]
        end
      end
      column_options fraud: {type: "boolean", value: nil},
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :fraud
          ds.where(fraud: value == "t")
        else
          framework
        end
      end
    end

    model PostgresResource do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager do |type, _request|
        [:location, :parent, :project] unless type == :association
      end
      columns [:name, :project, :location, :target_vm_size, :target_storage_size_gib, :ha_type, :target_version, :parent, :created_at]
      column_options ha_type: {type: "select", options: %w[none async sync].freeze, add_blank: true},
        target_version: {type: "select", options: Option::POSTGRES_VERSION_OPTIONS, add_blank: true},
        target_storage_size_gib: {type: "number"},
        project: ubid_input.call("Project"),
        parent: ubid_input.call("Parent"),
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :parent
          ubid_uuid_grep.call(ds, :parent_id, value)
        else
          framework
        end
      end
    end

    model PostgresServer do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager [:resource, :vm]
      columns do |type_symbol, request|
        cs = [:resource, :timeline_access, :synchronization_status, :version, :is_representative, :created_at]
        unless type_symbol == :search_form
          cs.prepend(:vm)
          cs.prepend(:ubid)
        end
        cs
      end
      column_options resource: ubid_input.call("Resource"),
        timeline_access: {type: "select", options: %w[push fetch].freeze, add_blank: true},
        synchronization_status: {type: "select", options: %w[ready catching_up].freeze, add_blank: true},
        version: {type: "select", options: Option::POSTGRES_VERSION_OPTIONS, add_blank: true},
        created_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :resource
          ubid_uuid_grep.call(ds, :resource_id, value)
        else
          framework
        end
      end
    end

    model Project do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      columns [:name, :reputation, :billing_info_id, :created_at]
      column_options reputation: {type: "select", options: %w[new verified limited].freeze, add_blank: true},
        created_at: {type: "text"}
    end

    model Strand do
      order [Sequel.desc(:try), Sequel.desc(:id)]
      columns do |type_symbol, request|
        if type_symbol == :search_form
          [:prog, :label, :try, :parent]
        else
          [:ubid, :prog, :label, :schedule, :try]
        end
      end
      column_options try: {type: "number", value: nil},
        parent: ubid_input.call("Parent")

      column_search_filter do |ds, column, value|
        case column
        when :parent
          ubid_uuid_grep.call(ds, :parent_id, value)
        when :try
          ds.where(Sequel[:try] >= value)
        end
      end
    end

    model Vm do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager do |type, _request|
        [:location, :vm_host, :hypervisor, :project, :strand, :semaphores] unless type == :association
      end
      columns [:name, :display_state, :project, :vm_host, :location, :arch, :boot_image, :family, :vcpus, :display_hypervisor, :created_at]
      column_options display_state: {type: "select", options: ["running", "creating", "starting", "rebooting", "deleting"], add_blank: true},
        arch: {type: "select", options: ["x64", "arm64"], add_blank: true},
        family: {type: "select", options: Option::VmFamilies.map(&:name), add_blank: true},
        vcpus: {type: "number"},
        display_hypervisor: {label: "Hypervisor", type: :text, value: ""},
        created_at: {type: "text"},
        project: ubid_input.call("Project"),
        vm_host: ubid_input.call("VmHost")
    end

    model BootImage do
      order [Sequel.desc(:created_at), Sequel.desc(:id)]
      eager [:vm_host]
      columns [:name, :version, :vm_host, :size_gib, :activated_at, :created_at]
      column_options vm_host: ubid_input.call("VmHost"),
        created_at: {type: "text"},
        activated_at: {type: "text"}

      column_search_filter do |ds, column, value|
        case column
        when :activated_at
          column_grep.call(ds, :activated_at, value)
        else
          framework
        end
      end
    end

    model VmHost do
      order Sequel[:vm_host][:id]
      eager [:location]
      eager_graph [:sshable, :provider]
      columns do |type_symbol, request|
        cs = [:sshable_host, :allocation_state, :arch, :location, :data_center, :provider_name, :family, :total_cores, :total_hugepages_1g]
        cs.prepend(:ubid) unless type_symbol == :search_form
        cs
      end
      column_options sshable_host: {label: "Sshable", type: :text, value: ""},
        provider_name: {label: "Provider", type: :text, value: ""},
        allocation_state: {type: "select", options: ["accepting", "draining", "unprepared"], add_blank: true},
        arch: {type: "select", options: ["x64", "arm64"], add_blank: true},
        family: {type: "select", options: Option::VmFamilies.map(&:name), add_blank: true},
        total_cores: {type: "number"},
        total_hugepages_1g: {type: "number"}

      column_search_filter do |ds, column, value|
        case column
        when :sshable_host
          column_grep.call(ds, Sequel[:sshable][:host], value)
        when :provider_name
          column_grep.call(ds, Sequel[:provider][:provider_name], value)
        end
      end
    end
  end

  def audit_log_paginate
    if @pagination_key
      @next_page_params["pagination_key"] = @pagination_key
      "Next Page"
    elsif @next_end_date
      @next_page_params["end"] = @next_end_date
      "Older Results"
    end
  end

  def strand_semaphore_action(strand_ds, allowed_progs, additional_semaphores: {}.freeze)
    r = request
    matched_path = r.matched_path
    semaphores = allowed_semaphores = %w[pause unpause destroy].freeze
    semaphores += additional_semaphores.values.flatten unless additional_semaphores.empty?
    r.post :ubid_uuid, semaphores do |strand_id, action|
      unless (strand = strand_ds.with_pk(strand_id))
        flash["error"] = "Strand not found, it was probably already deleted"
        r.redirect matched_path
      end

      prog = strand.prog.split("::").last
      if (!additional_semaphores[prog]&.include?(action) && !allowed_semaphores.include?(action)) ||
          !allowed_progs.include?(prog)
        raise "invalid strand"
      end

      case action
      when "unpause"
        Semaphore.where(strand_id: strand.id, name: "pause").delete
        strand.this.update(schedule: Sequel::CURRENT_TIMESTAMP)
      else
        Semaphore.incr(strand.id, action)
      end

      flash_action = case action
      when "destroy"
        "destroyed"
      when "pause", "unpause"
        action + "d"
      else
        "updated"
      end
      flash["notice"] = "Strand #{strand.ubid} #{flash_action}"
      r.redirect matched_path
    end
  end

  route do |r|
    r.public
    check_csrf!
    r.rodauth
    rodauth.require_authentication
    rodauth.require_account

    # simplecov:disable
    # The IdP is relied on for the second factor of OIDC logins.
    oidc_login = admin_oidc_provider_id && rodauth.authenticated_by.include?("omniauth")
    rodauth.require_two_factor_setup unless skip_webauthn_requirement || oidc_login

    if admin_oidc_provider_id && session["admin_viewer"] && r.post? && !r.path_info.start_with?(*VIEWER_ALLOWED_POST_PATHS)
      response.status = 403
      @page_title = "Your account has read-only access"
      response.write(view(content: ""))
      r.halt
    end

    r.exception_page_assets if Config.development?
    # simplecov:enable

    r.on "model", /([A-Z][a-zA-Z]+)/ do |model_name|
      begin
        @klass = Object.const_get(model_name)
      rescue NameError
        next
      end

      next unless @klass.is_a?(Class) && @klass < ResourceMethods::InstanceMethods

      r.get true do
        limit = 101
        ds = @klass.limit(limit).order(:id)

        if (after = typecast_params.ubid_uuid("after"))
          ds = ds.where { id > after }
        end

        @objects = ds.all

        if @objects.length == limit
          @objects.pop
          @after = @objects.last.ubid
        end

        view("objects")
      end

      r.on :ubid do |ubid|
        next unless (@obj = @klass[ubid])

        r.get true do
          view("object")
        end

        if (actions = OBJECT_ACTIONS[@obj.class.name])
          r.is actions.keys do |key|
            action = actions[key]
            next unless action.allow?(@obj)

            action_type = action.type
            @label = action.label
            @params = action.params

            r.get(action_type != :form) do
              if action_type == :direct
                url = action.call(@obj) || fail(CloverError.new(400, "InvalidRequest", "Action link is not available"))
                r.redirect url
              elsif action_type == :content && @params.empty?
                next view(content: action.call(@obj, **({request: r} if action.pass_request)))
              end
              view("object_action")
            end

            r.post(action_type != :direct) do
              begin
                params = @params.map { |k, v| typecast_params.send(*v[:typecast], k.to_s) }
              rescue Roda::RodaPlugins::TypecastParams::Error => e
                flash.now["error"] = "Invalid parameter submitted: #{e.param_name}"
                next view("object_action")
              end

              result = action.call(@obj, *params, **({request: r} if action.pass_request))
              if action_type == :content
                view(content: result)
              else
                flash["notice"] = action.flash
                r.redirect("/model/#{@obj.class}/#{ubid}")
              end
            end
          end
        end
      end
    end

    r.on "autoforme" do
      autoforme
    end

    r.get "archived-record-by-id" do
      @id = if (uuid = typecast_params.uuid("id"))
        UBID.from_uuidish(uuid)
      elsif (ubid = typecast_params.ubid("id"))
        begin
          UBID.parse(ubid)
        rescue UBIDParseError
          fail CloverError.new(400, "InvalidRequest", "Invalid UBID provided")
        end
      elsif typecast_params.nonempty_str("id")
        fail CloverError.new(400, "InvalidRequest", "Invalid UBID or UUID provided")
      end
      @model_name = typecast_params.nonempty_str("model_name") || UBID.class_for_ubid(@id.to_s)&.name
      @days = (typecast_params.pos_int("days") || 5).clamp(1, 15)
      @classes = available_classes
      @record = if @id
        fail CloverError.new(400, "InvalidRequest", "Could not determine model name from ID") unless @model_name
        DeletedRecord.find_by_id(@id.to_uuid, model_name: @model_name, days: @days)
      end

      view("archived_record_by_id")
    end

    r.get "vm-by-ipv4" do
      max_range = 6 * 60 * 60
      begin
        @end_time = typecast_params.datetime("end")&.to_time || Time.now
        @start_time = typecast_params.datetime("start")&.to_time || (@end_time - max_range)
      rescue Roda::RodaPlugins::TypecastParams::Error
        fail CloverError.new(400, "InvalidRequest", "Invalid start or end time")
      end
      if (@ips_param = typecast_params.nonempty_str("ips"))
        unless @start_time < @end_time && @end_time - @start_time <= max_range
          flash.now["error"] = "End time must be after start time, and the time range must be at most 6 hours"
          next view("vm_by_ipv4")
        end

        ips = @ips_param.split(",").filter_map {
          begin
            NetAddr.parse_net(it.strip).to_s
          rescue
            nil
          end
        }

        active_vms = Vm.from_ips(ips).map {
          {
            ip: it.assigned_vm_address.ip.to_s,
            created_at: it.created_at,
            archived_at: nil,
            vm_id: it.ubid,
            vm_name: it.name,
            boot_image: it.boot_image,
            project_id: it.project.ubid,
          }
        }
        deleted_vms = DeletedRecord.vms_by_ips(ips, time_range: @start_time...@end_time).map {
          {
            ip: it[:ip],
            created_at: it[:created_at],
            archived_at: it[:deleted_at],
            vm_id: UBID.to_ubid(it[:vm_id]),
            vm_name: it[:vm_name],
            boot_image: it[:boot_image],
            project_id: UBID.to_ubid(it[:project_id]),
          }
        }
        @vms = (active_vms + deleted_vms).sort_by { [it[:ip], -it[:created_at].to_i] }
      end

      view("vm_by_ipv4")
    end

    r.get "audit-log" do
      ds = DB[:audit_log]
      next_page_params = {}

      if (project_id = typecast_params.ubid_uuid("project"))
        ds = ds.where(project_id:)
        next_page_params["project"] = UBID.to_ubid(project_id)
      end

      audit_log_search(ds, resolve: nil, accounts_dataset: Account.dataset, month_limit: 6, min_end_date: MIN_AUDIT_LOG_END_DATE, next_page_params:)
      view("audit_log")
    end

    r.get "authentication-audit-log", ["admin", true].freeze do |admin|
      if admin
        @page_title = "Admin Authentication Audit Log"
        @account_name_map = DB[:admin_account].select_hash(:id, :login)
        table = :admin_account_authentication_audit_log
        accounts_dataset = DB[:admin_account]
        args = {account_columns: [:login].freeze}
      else
        @page_title = "Authentication Audit Log"
        table = :account_authentication_audit_log
        accounts_dataset = Account.dataset
      end

      authentication_audit_log_search(
        DB[table],
        accounts_dataset:,
        month_limit: 6,
        min_end_date: MIN_AUDIT_LOG_END_DATE,
        **args,
      )
      view("authentication_audit_log")
    end

    r.post "theme", %w[light dark system].freeze do |theme|
      if theme == "system"
        session.delete("theme")
      else
        session["theme"] = theme
      end
      r.redirect env["HTTP_REFERER"] || "/"
    end

    r.on "rollouts" do
      strand_ds = Strand.where(prog: ROLLOUT_PROGS)

      r.get true do
        @strands = strand_ds.order(:prog, :id).eager(:semaphores).all
        view("rollouts")
      end

      r.post "start", ROLLOUT_START_PROGS do |prog|
        started_by = rodauth.account_from_session[:login]
        st = if prog == "RolloutSemaphore"
          class_semaphore, increment = typecast_params.nonempty_str!(%w[class_semaphore increment].freeze)
          gap = typecast_params.pos_int!("gap")
          wait = typecast_params.nonempty_str("wait_label")
          location_id = typecast_params.ubid_uuid("location_id")

          unless ROLLOUT_SEMAPHORE_OPTIONS.include?(class_semaphore)
            flash["error"] = "invalid semaphore for class"
            r.redirect "/rollouts"
          end
          klass_name, semaphore = class_semaphore.split(" - ", 2)
          klass = Object.const_get(klass_name)

          ds = klass
          ds = ds.where(location_id:) if location_id && klass.columns.include?(:location_id)
          ids = ds.select_map(:id)

          case increment
          when "increment-no-wait"
            increment = true
            wait = false
          when "decrement"
            increment = false
          else
            increment = true
            wait ||= true
          end

          Prog.const_get(prog).assemble(semaphore:, ids:, gap:, increment:, wait:, started_by:, auto_exit: typecast_params.bool("auto_exit", false))
        elsif prog == "RolloutBootImage"
          image_name, version, arch = typecast_params.nonempty_str!(%w[image_name version arch].freeze)
          location_ids = typecast_params.array!(:ubid_uuid, "location_ids")
          concurrency = typecast_params.pos_int!("concurrency")
          exclude_minio_hosts = typecast_params.bool("exclude_minio_hosts")
          pause_stages = typecast_params.bool("pause_stages")

          unless Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig(image_name, arch, version)
            flash["error"] = "invalid version for boot image"
            r.redirect "/rollouts"
          end

          exclude_vm_host_ids = typecast_params.str("exclude_vm_host_ids").to_s.split(",").filter_map do |id|
            id = id.strip
            next if id.empty?
            uuid = UUID_REGEXP.match?(id) ? id : UBID.to_uuid(id)
            unless uuid
              flash["error"] = "invalid vm host id: #{id}"
              r.redirect "/rollouts"
            end
            uuid
          end

          Prog.const_get(prog).assemble(image_name:, version:, arch:, concurrency:,
            exclude_minio_hosts:, exclude_vm_host_ids:, location_ids:, pause_stages:, started_by:)
        else
          gap = typecast_params.pos_int!("gap")
          Prog.const_get(prog).assemble(gap:, started_by:, auto_exit: typecast_params.bool("auto_exit", false))
        end

        flash["notice"] = "Started rollout strand: #{st.ubid}"
        r.redirect "/rollouts"
      end

      strand_semaphore_action(strand_ds, ROLLOUT_PROGS,
        additional_semaphores: {"RolloutRhizome" => %w[github_runners_work].freeze, "RolloutBootImage" => %w[rollback].freeze})
    end

    r.on "remove-boot-images" do
      r.get true do
        @groups = BootImage
          .left_join(:vm_storage_volume, boot_image_id: Sequel[:boot_image][:id])
          .select_group(Sequel[:boot_image][:name], Sequel[:boot_image][:version])
          .select_append(
            Sequel.function(:count, Sequel[:boot_image][:id]).distinct.as(:image_count),
            Sequel.function(:count, Sequel[:vm_storage_volume][:id]).as(:volume_count),
          )
          .order(Sequel[:boot_image][:name], Sequel[:boot_image][:version])
          .naked
          .all
        view("remove_boot_images")
      end

      r.is "confirm" do
        @name, @version = typecast_params.nonempty_str!(%w[name version].freeze)

        images_ds = BootImage.where(name: @name, version: @version)
        # Only images with no active storage volumes (i.e. no active VM) can be removed.
        removable_ds = images_ds.exclude(id: VmStorageVolume.exclude(boot_image_id: nil).select(:boot_image_id))

        r.get do
          @total_count = images_ds.count
          @removable_count = removable_ds.count
          view("remove_boot_images_confirm")
        end

        r.post do
          image_ids = removable_ds.select_map(:id)
          Strand.import(
            [:id, :prog, :label, :stack],
            image_ids.map { [Strand.generate_uuid, "RemoveBootImage", "start", Sequel.pg_jsonb_wrap([{subject_id: it}])] },
          )
          flash["notice"] = "Scheduled removal of #{image_ids.length} boot image(s) for #{@name} #{@version}"
          r.redirect "/remove-boot-images"
        end
      end
    end

    r.on "kubernetes-node-image" do
      strand_ds = Strand.where(prog: "Kubernetes::BuildNodeImage")

      r.is do
        r.get do
          @strands = strand_ds.order(:id).all
          @location_names = Location.where(id: @strands.map { it.stack[0]["location_id"] }).select_hash(:id, :display_name)
          view("kubernetes_node_image")
        end

        r.post do
          kubernetes_version, image_version = typecast_params.nonempty_str!(%w[kubernetes_version image_version].freeze)
          location_id = typecast_params.ubid_uuid!("location_id")

          error = if !Option.kubernetes_versions.include?(kubernetes_version)
            "invalid kubernetes version"
          elsif Option.kubernetes_locations.none? { it.id == location_id }
            "invalid location for kubernetes"
          elsif !Validation::ALLOWED_MACHINE_IMAGE_VERSION_LABEL_PATTERN.match?(image_version)
            "invalid image version"
          end

          if error
            flash["error"] = error
            r.redirect
          end

          begin
            st = Prog::Kubernetes::BuildNodeImage.assemble(kubernetes_version:, location_id:, image_version:)
          rescue RuntimeError => e
            flash["error"] = e.message
          else
            flash["notice"] = "Started kubernetes node image build strand: #{st.ubid}"
          end
          r.redirect
        end
      end

      r.post :ubid_uuid, "destroy" do |strand_id|
        unless (strand = strand_ds.with_pk(strand_id))
          flash["error"] = "Strand not found, it was probably already deleted"
          r.redirect "/kubernetes-node-image"
        end

        Semaphore.incr(strand.id, "destroy")
        flash["notice"] = "Destroying node image build strand: #{strand.ubid}"
        r.redirect "/kubernetes-node-image"
      end
    end

    r.on "base-machine-images" do
      # Base machine images are the machine images owned by the machine images
      # service project.
      mi_ds = MachineImage.where(project_id: Config.machine_images_service_project_id)

      r.get true do
        @machine_images = mi_ds.eager(:latest_version).order(:name, :arch).all
        view("base_machine_images")
      end

      r.on :ubid_uuid do |mi_id|
        next unless (@machine_image = mi_ds.with_pk(mi_id))

        r.get true do
          @strands = Strand.where(prog: "MachineImage::CreateBaseVersion")
            .where(Sequel.pg_jsonb_op(:stack).get(0).get_text("machine_image_id") => @machine_image.id)
            .all
          existing_versions = @machine_image.versions_dataset.select_map(:version)
          catalog_versions = Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig(@machine_image.name, @machine_image.arch)&.keys.to_a
          @available_versions = (catalog_versions - existing_versions).sort
          view("base_machine_image")
        end

        r.post "download-version" do
          version = typecast_params.nonempty_str!("version")

          begin
            st = Prog::MachineImage::CreateBaseVersion.assemble(name: @machine_image.name, version:, location_id: @machine_image.location_id)
          rescue MachineImageError => e
            flash["error"] = e.message
            r.redirect "/base-machine-images/#{@machine_image.ubid}"
          end

          flash["notice"] = "Started base machine image version build: #{st.ubid}"
          r.redirect "/base-machine-images/#{@machine_image.ubid}"
        end
      end
    end

    r.on "local-e2e" do
      strand_ds = Strand.where(Sequel.like(:prog, "Test::%"))

      r.is do
        r.get do
          @strands = strand_ds.order(:prog, :id).eager(:semaphores).all
          view("local_e2e")
        end

        r.post do
          provider = typecast_params.nonempty_str("provider")
          raise "invalid local E2E provider" unless LOCAL_E2E_PROVIDERS.include?(provider)
          progs = typecast_params.array!(:nonempty_str, "progs")

          sts = if typecast_params.bool("loop")
            [Prog::Test::LocalE2eLoop.assemble(provider:, progs:)]
          else
            progs.map do |prog|
              Prog::Test::LocalE2eLoop.check_prog(prog)
              Prog::Test.const_get(prog).assemble(provider:, local_e2e: true)
            end
          end

          flash["notice"] = "Started local E2E strand(s): #{sts.map(&:ubid).join(" ")}"
          r.redirect
        end
      end

      strand_semaphore_action(strand_ds, LOCAL_E2E_PROGS + ["LocalE2eLoop"])
    end

    r.is "setup-vm-host" do
      r.get do
        @unprepared_hosts = VmHost.where(allocation_state: "unprepared")
          .reverse(:created_at, :id)
          .eager(:sshable, :provider, :strand, :assigned_subnets, :storage_devices)
          .all
        view("setup_vm_host")
      end

      r.post do
        hosts_input, family, provider_name, vhost_block_backend_version =
          typecast_params.nonempty_str!(%w[hosts family provider_name vhost_block_backend_version].freeze)
        location_id = typecast_params.ubid_uuid!("location_id")
        default_boot_images = typecast_params.array(:nonempty_str, "default_boot_images") || []
        install_os = typecast_params.bool("install_os") || false
        ipv6_disabled = typecast_params.bool("ipv6_disabled") || false
        custom_kernel_version = typecast_params.nonempty_str("custom_kernel_version")

        hosts = hosts_input.lines.map(&:strip).reject(&:empty?).map do |line|
          unless /\A(?<server_identifier>[^,\s]+)\s*,\s*(?<host>[^,\s]+)(?:\s*,\s*(?<ipv4_subnet>[^,\s]+))?(?:\s*,\s*(?<net6>[^,\s]+))?\z/ =~ line
            fail CloverError.new(400, "InvalidRequest", "invalid host line: #{line}")
          end

          begin
            NetAddr::IPv4.parse(host)
          rescue NetAddr::ValidationError
            fail CloverError.new(400, "InvalidRequest", "invalid IPv4 address: #{host}")
          end

          if ipv4_subnet
            begin
              ipv4_subnet = NetAddr::IPv4Net.parse(ipv4_subnet).to_s
            rescue NetAddr::ValidationError
              fail CloverError.new(400, "InvalidRequest", "invalid IPv4 subnet: #{ipv4_subnet}")
            end
          end

          if net6
            begin
              net6 = NetAddr::IPv6Net.parse(net6).to_s
            rescue NetAddr::ValidationError
              fail CloverError.new(400, "InvalidRequest", "invalid IPv6 subnet: #{net6}")
            end
          end

          [server_identifier, host, ipv4_subnet, net6, VmHost.generate_uuid]
        end

        if HostProvider::API_PROVIDER_NAMES.include?(provider_name)
          hosts.each do |server_identifier, _, _, _, id|
            HostProvider.new do |hp|
              hp.id = id
              hp.provider_name = provider_name
              hp.server_identifier = server_identifier
            end.api.set_server_name(UBID.to_ubid(id))
          end
        end

        started = DB.ignore_duplicate_queries do
          DB.transaction do
            hosts.map do |server_identifier, host, ipv4_subnet, net6, id|
              st = Prog::Vm::HostNexus.assemble(host, location_id:, family:, provider_name:,
                server_identifier:, vhost_block_backend_version:, default_boot_images:, install_os:,
                id:, set_server_name: false, custom_kernel_version:, ipv4_subnets: Array(ipv4_subnet), net6:, ipv6_disabled:)
              "#{st.ubid} (#{provider_name} #{server_identifier})"
            end
          end
        end
        flash["notice"] = "VM host setup started: #{started.join(", ")}"
        r.redirect
      end
    end

    r.get "snoozed-pages" do
      effective_snooze = DB[:page_snooze]
        .distinct(:page_id)
        .reverse(:page_id, :snooze_until, :created_at, :id)
        .select(:page_id, :snooze_until, :snoozed_by, :note)

      @snoozed_pages = Page.active
        .join(effective_snooze.as(:ps), page_id: :id)
        .where(Sequel::CURRENT_TIMESTAMP < :snooze_until)
        .order(Sequel[:ps][:snooze_until])
        .select_all(:page)
        .select_append(Sequel[:ps][:snooze_until], Sequel[:ps][:snoozed_by], Sequel[:ps][:note])
        .all

      view("snoozed_pages")
    end

    r.get "admin-list" do
      @admins = DB[:admin_account].select_order_map(:login)
      view("admin_list")
    end

    r.get "github-runner-usage" do
      @arch = (typecast_params.str("arch") == "arm64") ? "arm64" : "x64"

      vcpus_expr = Sequel.case(
        [[{label: "ubicloud"}, 2], [{label: "ubicloud-arm"}, 2]],
        Sequel.cast(Sequel.function(:regexp_replace, :label, '^.*(?:standard|premium)-(\d+).*$', '\1'), Integer),
      )

      runners = DB[:github_runner]
        .select(Sequel[:github_runner][:id], :installation_id, :vm_id, :location_id, :allocated_at, vcpus_expr.as(:vcpus))
        .send((@arch == "arm64") ? :where : :exclude, Sequel[:label].like("%-arm%"))

      r_vcpus = Sequel[:r][:vcpus]
      v_vcpus = Sequel[:v][:vcpus]
      v_family = Sequel[:v][:family]
      count_f = ->(cond) { Sequel.function(:count).*.filter(cond) }
      standard_sizes = [2, 4, 8, 16, 30, 60]
      premium_sizes = [2, 4, 8, 16, 30]
      alien_sizes = [2, 4, 8, 16, 32]

      quota_default = ProjectQuota.default_quotas[(@arch == "arm64") ? "GithubRunnerVCpuArm" : "GithubRunnerVCpu"]
      quota_expr = effective_quota_expr(quota_default, Sequel[:pq][:value], Sequel[:p][:reputation])

      aws_quota_default = ProjectQuota.default_quotas[(@arch == "arm64") ? "GithubRunnerVCpuArmAws" : "GithubRunnerVCpuAws"]
      aws_quota_expr = effective_quota_expr(aws_quota_default, Sequel[:pq_aws][:value], Sequel[:p][:reputation])
      spill_expr = Sequel.cast(Sequel.pg_jsonb_op(Sequel[:p][:feature_flags]).get_text("spill_to_alien_runners"), :boolean)
      aws_quota_display_expr = Sequel.case({spill_expr => aws_quota_expr}, 0)
      family_expr = Sequel.case({Sequel.pg_jsonb(Sequel[:i][:allocator_preferences]).get("family_filter").contains(["premium"]) => "premium"}, "standard")
      aws_location_id = Config.github_runner_aws_location_id
      aws_vcpus_expr = aws_location_id ? Sequel.function(:coalesce, Sequel.function(:sum, r_vcpus).filter(Sequel[:r][:location_id] => aws_location_id), 0) : Sequel.cast(0, Integer)
      no_alien_expr = Sequel.cast(Sequel.pg_jsonb_op(Sequel[:p][:feature_flags]).get_text("no_alien_runners"), :boolean)

      gcp_size_exprs = []
      if @arch == "x64"
        gcp_location_id = Config.github_runner_gcp_location_id
        gcp_size_exprs.concat([8, 16, 32].map { count_f.call(Sequel[:v][:location_id] => gcp_location_id, v_vcpus => it).as(:"g#{it}") })
        @gcp_vcpus, @gcp_runners = Vm.where(location_id: gcp_location_id).get([
          Sequel.function(:coalesce, Sequel.function(:sum, :vcpus), 0).as(:vcpus),
          Sequel.function(:count).*.as(:runners),
        ])
      end

      @data = DB.from(runners.as(:r))
        .left_join(Sequel[:github_installation].as(:i), id: Sequel[:r][:installation_id])
        .left_join(Sequel[:project].as(:p), id: Sequel[:i][:project_id])
        .left_join(Sequel[:project_quota].as(:pq), project_id: Sequel[:p][:id], quota_id: quota_default["id"])
        .left_join(Sequel[:project_quota].as(:pq_aws), project_id: Sequel[:p][:id], quota_id: aws_quota_default["id"])
        .left_join(Sequel[:vm].as(:v), id: Sequel[:r][:vm_id])
        .select(
          Sequel[:i][:id],
          Sequel[:i][:name],
          family_expr.as(:family),
          quota_expr.as(:quota),
          aws_quota_display_expr.as(:aws_quota),
          no_alien_expr.as(:no_alien),
        )
        .select_append(
          *standard_sizes.map { count_f.call(r_vcpus => it).as(:"r#{it}") },
          *{r: :runner, v: :vm}.flat_map { |k, prefix|
            [
              Sequel.function(:coalesce, Sequel.function(:sum, Sequel[k][:vcpus]).filter(~Sequel.expr(Sequel[k][:allocated_at] => nil)), 0).as(:"allocated_#{prefix}_vcpus"),
              Sequel.function(:coalesce, Sequel.function(:sum, Sequel[k][:vcpus]), 0).as(:"#{prefix}_vcpus"),
            ]
          },
          aws_vcpus_expr.as(:aws_vcpus),
          *standard_sizes.map { count_f.call(v_family => "standard", v_vcpus => it).as(:"s#{it}") },
          *premium_sizes.map { count_f.call(v_family => "premium", v_vcpus => it).as(:"p#{it}") },
          *alien_sizes.map { count_f.call(v_family.like("m%") & Sequel.expr(v_vcpus => it)).as(:"a#{it}") },
          *gcp_size_exprs,
        )
        .group(Sequel[:i][:id], Sequel[:i][:name], family_expr, :quota, :aws_quota, :no_alien)
        .reverse(:runner_vcpus, :vm_vcpus)
        .all

      @family_utilization = VmHost.where(allocation_state: "accepting", location_id: Location::GITHUB_RUNNERS_ID, arch: @arch)
        .select_group(:family)
        .select_append { round(sum(:used_cores) * 100.0 / sum(:total_cores), 2).cast(:float).as(:vcpu_util) }
        .select_append { round(sum(:used_hugepages_1g) * 100.0 / sum(:total_hugepages_1g), 2).cast(:float).as(:hugepage_util) }
        .to_hash(:family, [:vcpu_util, :hugepage_util])

      @spilled_vcpus, @spilled_runners = GithubRunner.aws_vm_usage(arch: @arch)
      @aws_vpcs = DB[:github_installation_private_subnet].where(location_id: Config.github_runner_aws_location_id).count

      view("github_runner_usage")
    end

    r.get "github-runner-revenue" do
      if typecast_params.str("period") == "week"
        @period = "week"
        period_days = 7
        end_date = Date.today + 8 - Date.today.cwday
      else
        @period = "day"
        period_days = 1
        end_date = Date.today + 1
      end
      runner_rates = BillingRate.from_resource_type("GitHubRunnerMinutes").to_h { [it["id"], it] }
      @first_day = Date.new(2026, 11, 24)
      billed_since = runner_rates.each_value.map { it["active_from"] }.min.to_date
      max_count = (end_date - billed_since).to_i / period_days
      @count = [typecast_params.pos_int("count") || 8, max_count].min
      begin_date = end_date - period_days * @count
      day = Sequel.function(:lower, :span)
      tags = Sequel.pg_jsonb_op(:resource_tags)
      tag_minutes = ->(key) { Sequel.function(:coalesce, tags.get_text(key).cast(:integer), 0) }
      sum_spilled_minutes = ->(family) { Sequel.function(:sum, tag_minutes.call("aws_#{family}_minutes") + tag_minutes.call("gcp_#{family}_minutes")) }

      records = DB[:billing_record]
        .where(billing_rate_id: runner_rates.keys)
        .where { Sequel.pg_range(it.span).overlaps(Sequel.pg_range(begin_date.to_time...end_date.to_time)) }
        .select_group(day.as(:day), :billing_rate_id)
        .select_append { sum(:amount).as(:minutes) }
        .select_append(sum_spilled_minutes.call("standard").as(:spilled_standard_minutes), sum_spilled_minutes.call("premium").as(:spilled_premium_minutes))
        .all

      buckets = Array.new(@count) do |i|
        bucket_begin = end_date - period_days * (i + 1)
        {begin_date: bucket_begin, split_recorded: bucket_begin >= @first_day, metal_standard: 0, spilled_standard: 0, metal_premium: 0, spilled_premium: 0}
      end
      records.each do |row|
        bucket = buckets[(end_date - row[:day].to_date - 1).to_i / period_days]
        rate = runner_rates[row[:billing_rate_id]]
        price = rate["unit_price"]
        bucket[:spilled_standard] += row[:spilled_standard_minutes] * price
        bucket[:spilled_premium] += row[:spilled_premium_minutes] * price
        metal_revenue = (row[:minutes] - row[:spilled_standard_minutes] - row[:spilled_premium_minutes]) * price
        if rate["resource_family"].start_with?("premium")
          bucket[:metal_premium] += metal_revenue
        else
          bucket[:metal_standard] += metal_revenue
        end
      end

      split_cost = ->(bucket, key) { bucket[:split_recorded] ? table_cost(bucket[key], digits: 0) : "-" }
      @data = buckets.map do |bucket|
        spilled = bucket[:spilled_standard] + bucket[:spilled_premium]
        total = bucket[:metal_standard] + bucket[:metal_premium] + spilled
        spilled_share = (bucket[:split_recorded] && !total.zero?) ? format("%.1f%%", spilled * 100 / total) : "-"
        {
          @period.capitalize => bucket[:begin_date].to_s,
          "Metal Standard" => split_cost.call(bucket, :metal_standard),
          "Spilled Standard" => split_cost.call(bucket, :spilled_standard),
          "Metal Premium" => split_cost.call(bucket, :metal_premium),
          "Spilled Premium" => split_cost.call(bucket, :spilled_premium),
          "Total" => table_cost(total, digits: 0),
          "Spilled Share" => spilled_share,
        }
      end

      view("github_runner_revenue")
    end

    r.get "us-fleet" do
      us_location_ids = [Location::LEASEWEB_WDC02_ID]
      quota_default = ProjectQuota.default_quotas["GithubRunnerVCpu"]
      gi = Sequel[:github_installation]
      prefs = Sequel.pg_jsonb_op(gi[:allocator_preferences])

      installations = DB[:github_installation]
        .join(Sequel[:project].as(:p), id: gi[:project_id])
        .left_join(Sequel[:project_quota].as(:pq), project_id: Sequel[:p][:id], quota_id: quota_default["id"])
        .where(prefs["location_filter"].contains(us_location_ids) | prefs["location_preference"].contains(us_location_ids))
        .select(
          gi[:id],
          gi[:name],
          gi[:project_id],
          gi[:allocator_preferences],
          Sequel[:p][:name].as(:project_name),
          Sequel[:p][:reputation],
          effective_quota_expr(quota_default, Sequel[:pq][:value], Sequel[:p][:reputation]).as(:quota),
        )
        .order(Sequel.desc(:quota), gi[:name])
        .all

      us_total_quota = installations.uniq { it[:project_id] }.sum { it[:quota] }
      @installations = installations.map do |row|
        {
          "Installation" => table_link(row[:name], "/model/GithubInstallation/#{UBID.to_ubid(row[:id])}"),
          "Project" => table_link(row[:project_name], "/model/Project/#{UBID.to_ubid(row[:project_id])}"),
          "Reputation" => row[:reputation],
          "US Only" => row[:allocator_preferences]["location_filter"] == us_location_ids,
          "GithubRunnerVCpu Quota" => row[:quota],
        }
      end

      vmh = Sequel[:vm_host]
      hosts = DB[:vm_host]
        .where(vmh[:location_id] => us_location_ids)
        .select(
          vmh[:id],
          vmh[:allocation_state],
          vmh[:arch],
          vmh[:family],
          vmh[:data_center],
          (vmh[:total_cpus] * vmh[:used_cores] / Sequel.function(:nullif, vmh[:total_cores], 0)).as(:used_vcpus),
          vmh[:total_cpus].as(:total_vcpus),
          vmh[:used_hugepages_1g],
          vmh[:total_hugepages_1g],
        )

      @hosts = hosts.order(vmh[:arch], vmh[:allocation_state], vmh[:data_center], vmh[:id]).map do |row|
        {
          "Host" => UBID.to_ubid(row[:id]),
          "State" => row[:allocation_state],
          "Arch" => row[:arch],
          "Family" => row[:family],
          "Data Center" => row[:data_center],
          "vCPUs" => "#{row[:used_vcpus]} / #{row[:total_vcpus]}",
          "Hugepages" => "#{row[:used_hugepages_1g]} / #{row[:total_hugepages_1g]}",
        }
      end

      sum = ->(column) { Sequel.function(:coalesce, Sequel.function(:sum, column), 0) }
      runner_host_ids = DB[:boot_image]
        .where(Sequel.like(:name, "github-%"))
        .exclude(activated_at: nil)
        .select(:vm_host_id)
      runner_capacity = hosts
        .where(vmh[:id] => runner_host_ids)
        .where(vmh[:allocation_state] => "accepting")
        .from_self
        .select_group(:arch)
        .select_append(
          Sequel.function(:count).*.as(:host_count),
          sum.call(:used_vcpus).as(:used_vcpus),
          sum.call(:total_vcpus).as(:total_vcpus),
          sum.call(:used_hugepages_1g).as(:used_hugepages_1g),
          sum.call(:total_hugepages_1g).as(:total_hugepages_1g),
        )
        .order(:arch)
        .to_hash(:arch)

      fleet_vcpus = runner_capacity.dig("x64", :total_vcpus) || 0
      @quota_vs_fleet = [{
        "GithubRunnerVCpu Quota" => us_total_quota,
        "x64 Runner vCPUs" => fleet_vcpus,
        "Quota / Fleet" => fleet_vcpus.positive? ? format("%.2fx", us_total_quota.fdiv(fleet_vcpus)) : "-",
      }]

      @runner_capacity = runner_capacity.values.map do |row|
        {
          "Arch" => row[:arch],
          "Hosts" => row[:host_count],
          "vCPUs" => "#{row[:used_vcpus]} / #{row[:total_vcpus]}",
          "Hugepages" => "#{row[:used_hugepages_1g]} / #{row[:total_hugepages_1g]}",
        }
      end

      view("us_fleet")
    end

    r.get "cogs" do
      if (@rate = BigDecimal(typecast_params.nonempty_str("rate") || "1.09", exception: false))
        unless @rate.positive? && @rate.finite? && @rate.exponent.between?(0, 1)
          fail CloverError.new(400, "InvalidRequest", "invalid conversion rate")
        end
      else
        fail CloverError.new(400, "InvalidRequest", "invalid conversion rate")
      end

      minio_host_ids = Vm.where(id: MinioServer.select(:vm_id)).exclude(vm_host_id: nil).select(:vm_host_id)
      pg_vm = Sequel[id: DB[:postgres_server].select(:vm_id)]
      k8s_vm = Sequel[id: DB[:kubernetes_node].select(:vm_id)]
      # Burstable VMs get only a part of their vCPUs on the host.
      allocated_vcpus = Sequel.function(:coalesce, :cpu_percent_limit, Sequel[:vcpus] * 100) / Sequel.cast(100, :numeric)
      vm_vcpus = DB[:vm]
        .where(vm_host_id: DB[:vm_host].where(location_id: COGS_LOCATION_IDS).exclude(location_id: Location::GITHUB_RUNNERS_ID).select(:id))
        .select_group(Sequel[:vm][:vm_host_id].as(:id))
        .select_append(
          Sequel.function(:sum, Sequel.case([[pg_vm, 0], [k8s_vm, 0]], allocated_vcpus)).as(:vm_vcpus),
          Sequel.function(:sum, Sequel.case([[pg_vm, allocated_vcpus]], 0)).as(:pg_vcpus),
          Sequel.function(:sum, Sequel.case([[k8s_vm, allocated_vcpus]], 0)).as(:k8s_vcpus),
        )

      memory_per_vcpu = Sequel.case({"arm64" => 3.2}, 4, Sequel[:vm_host][:arch])
      sellable_vcpus = Sequel.function(:greatest,
        Sequel.function(:least,
          Sequel.function(:coalesce, Sequel[:vm_host][:total_cpus], 0) - 1,
          Sequel.function(:floor, Sequel[:vm_host][:total_hugepages_1g] / memory_per_vcpu)), 0).cast(:integer)
      monthly_price = Sequel[:vm_host_inventory][:monthly_price]
      monthly_usd = Sequel.case({"EUR" => monthly_price * @rate}, monthly_price, Sequel[:vm_host_inventory][:currency])
      server_type = Sequel.function(:coalesce, Sequel.function(:split_part, Sequel[:vm_host_inventory][:server_model], "-", 1), "unknown")

      hosts = DB[:vm_host]
        .join(:location, id: :location_id)
        .join(:vm_host_inventory, id: Sequel[:vm_host][:id])
        .left_join(vm_vcpus.as(:vv), id: Sequel[:vm_host][:id])
        .exclude(Sequel[:vm_host][:id] => minio_host_ids)
        .exclude(Sequel[:vm_host][:allocation_state] => "unprepared")
        .where(Sequel[:vm_host][:location_id] => COGS_LOCATION_IDS)
        .select(
          Sequel[:location][:name].as(:location),
          Sequel[:vm_host][:location_id],
          Sequel[:vm_host][:family],
          Sequel[:vm_host][:arch],
          sellable_vcpus.as(:sellable_vcpus),
          monthly_usd.as(:monthly_usd),
          server_type.as(:server_type),
          Sequel.function(:coalesce, Sequel[:vm_host][:total_cpus], 0).as(:total_vcpus),
          Sequel.function(:coalesce, Sequel[:vm_host][:used_cores] * Sequel[:vm_host][:total_cpus] / Sequel.function(:nullif, Sequel[:vm_host][:total_cores], 0), 0).as(:used_vcpus),
          Sequel[:vm_host][:total_hugepages_1g],
          Sequel[:vm_host][:used_hugepages_1g],
          Sequel[:vv][:vm_vcpus],
          Sequel[:vv][:pg_vcpus],
          Sequel[:vv][:k8s_vcpus],
        )
        .all

      runner_hosts, inventory_hosts = hosts.partition { it[:location_id] == Location::GITHUB_RUNNERS_ID }
      @by_location = inventory_hosts.group_by { [it[:location_id], it[:location]] }.sort_by { |(location_id, _), _| COGS_LOCATION_IDS.index(location_id) }.map do |(_, location), group|
        cogs_row(group, {"Location" => location})
      end
      @by_type = inventory_hosts.group_by { it[:server_type] }.sort_by(&:first).map do |type, group|
        cogs_row(group, {"Type" => type})
      end

      @runners_by_type = runner_hosts.group_by { [it[:server_type], it[:arch], it[:family]] }.sort_by(&:first).map do |(type, arch, family), group|
        cogs_runner_row(group, {"Type" => type, "Arch" => arch, "Family" => family})
      end
      @runners_by_family = runner_hosts.group_by { [it[:family], it[:arch]] }.sort_by(&:first).map do |(family, arch), group|
        cogs_runner_row(group, {"Family" => family, "Arch" => arch})
      end

      view("cogs")
    end

    r.get "unallocated-vms" do
      now = Time.now
      vms = Vm
        .where(vm_host_id: nil, location_id: Location.exclude(provider: %w[aws gcp]).select(:id))
        .where(id: Semaphore.where(name: "waiting_for_capacity").select(:strand_id))
        .where { created_at < Sequel::CURRENT_TIMESTAMP - Sequel.cast("1 minute", :interval) }
        .order(:created_at, :id)
        .limit(100)
      runner_vm_ids = GithubRunner.exclude(vm_id: nil).select(:vm_id)

      @runner_vms = vms.where(id: runner_vm_ids).eager(github_runner: :installation).all.map do |vm|
        runner = vm.github_runner
        installation = runner.installation
        {
          "Runner" => table_link(runner.ubid, "/model/GithubRunner/#{runner.ubid}"),
          "VM" => table_link(vm.ubid, "/model/Vm/#{vm.ubid}"),
          "Installation" => table_link(installation.name, "/model/GithubInstallation/#{installation.ubid}"),
          "Label" => runner.label,
          "Waited" => format_seconds((now - vm.created_at).to_i),
          "Created At" => vm.created_at,
        }
      end

      @other_vms = vms.exclude(id: runner_vm_ids).eager(:location, :project).all.map do |vm|
        {
          "VM" => table_link(vm.name, "/model/Vm/#{vm.ubid}"),
          "Location" => vm.location.name,
          "Arch" => vm.arch,
          "Family" => vm.family,
          "vCPUs" => vm.vcpus,
          "Created At" => vm.created_at,
          "Waited" => format_seconds((now - vm.created_at).to_i),
          "Project" => table_link(vm.project.name, "/model/Project/#{vm.project.ubid}"),
        }
      end

      view("unallocated_vms")
    end

    r.get "vm-host-usage" do
      @locations = Location.where(id: VmHost.select(:location_id)).select_order_map([:name, :id]).map { |name, id| [name, UBID.to_ubid(id)] }
      @archs = %w[x64 arm64].freeze
      @core_counts = VmHost.exclude(total_cores: nil).distinct.select_order_map(:total_cores)
      @states = %w[unprepared accepting draining].freeze
      @providers = HostProvider.distinct.select_order_map(:provider_name)

      @location_id = typecast_params.ubid("location_id")
      @arch = typecast_params.nonempty_str("arch")
      @cores = typecast_params.pos_int("cores")
      @state = typecast_params.nonempty_str("state")
      @provider = typecast_params.nonempty_str("provider")

      unless r.query_string.empty?
        storage_agg = DB[:storage_device]
          .select_group(:vm_host_id)
          .select_append(
            Sequel.function(:sum, :total_storage_gib).as(:total_storage),
            Sequel.function(:sum, :available_storage_gib).as(:available_storage),
          )

        boot_agg = DB[:boot_image]
          .select_group(:vm_host_id)
          .select_append(Sequel.function(:count, :name).distinct.as(:image_types))

        vm_agg = DB[:vm]
          .select_group(:vm_host_id)
          .select_append(Sequel.function(:count).*.as(:vm_count))

        ip4_agg = DB[:ipv4_address]
          .join(:address, [:cidr])
          .left_join(:assigned_vm_address, Sequel[:assigned_vm_address][:ip] => Sequel[:ipv4_address][:ip])
          .left_join(:assigned_host_address, Sequel[:assigned_host_address][:ip] => Sequel[:ipv4_address][:ip])
          .select_group(Sequel[:address][:routed_to_host_id])
          .select_append(
            Sequel.function(:count).*.as(:total_ip4),
            Sequel.function(:count).*.filter(Sequel[:assigned_vm_address][:ip] => nil, Sequel[:assigned_host_address][:ip] => nil).as(:available_ip4),
          )

        vmh = Sequel[:vm_host]
        vm_host_id = vmh[:id]
        ds = VmHost
          .join(Sequel[:location], id: vmh[:location_id])
          .left_join(storage_agg.as(:sd), vm_host_id:)
          .left_join(boot_agg.as(:bi), vm_host_id:)
          .left_join(ip4_agg.as(:ip), routed_to_host_id: vmh[:id])
          .left_join(vm_agg.as(:vm), vm_host_id:)
          .left_join(Sequel[:host_provider].as(:hp), id: vmh[:id])
          .left_join(Sequel[:vm_host_inventory].as(:inv), id: vmh[:id])
          .select(
            vmh[:id],
            Sequel[:location][:name].as(:location),
            vmh[:allocation_state],
            vmh[:data_center],
            Sequel[:hp][:provider_name],
            vmh[:family],
            vmh[:os_version],
            Sequel[:inv][:server_model],
            Sequel[:inv][:uplink],
            Sequel.function(:coalesce, Sequel[:vm][:vm_count], 0).as(:vm_count),
            vmh[:used_cores],
            vmh[:total_cores],
            vmh[:used_hugepages_1g],
            vmh[:total_hugepages_1g],
            Sequel.function(:coalesce, Sequel[:sd][:available_storage], 0).as(:available_storage),
            Sequel.function(:coalesce, Sequel[:sd][:total_storage], 0).as(:total_storage),
            Sequel.function(:coalesce, Sequel[:bi][:image_types], 0).as(:image_types),
            Sequel.function(:coalesce, Sequel[:ip][:available_ip4], 0).as(:available_ip4),
            Sequel.function(:coalesce, Sequel[:ip][:total_ip4], 0).as(:total_ip4),
          )
          .order(Sequel[:location][:name], vmh[:data_center], vmh[:family], vmh[:id])

        ds = ds.where(vmh[:location_id] => UBID.parse(@location_id).to_uuid) if @location_id
        ds = ds.where(vmh[:arch] => @arch) if @arch
        ds = ds.where(vmh[:total_cores] => @cores) if @cores
        ds = ds.where(vmh[:allocation_state] => @state) if @state
        ds = ds.where(Sequel[:hp][:provider_name] => @provider) if @provider

        @data = ds.map do |row|
          used_storage = row[:total_storage] - row[:available_storage]
          used_ip4 = row[:total_ip4] - row[:available_ip4]
          {
            ubid: UBID.to_ubid(row[:id]),
            location: row[:location],
            state: row[:allocation_state],
            datacenter: row[:data_center],
            provider: row[:provider_name],
            family: row[:family],
            os_version: row[:os_version],
            server_model: row[:server_model],
            uplink: row[:uplink],
            vms: row[:vm_count],
            cores: "#{row[:used_cores]} / #{row[:total_cores]}",
            hugepages: "#{row[:used_hugepages_1g]} / #{row[:total_hugepages_1g]}",
            storage_gib: "#{used_storage} / #{row[:total_storage]}",
            ip4: "#{used_ip4} / #{row[:total_ip4]}",
            image_types: row[:image_types],
          }
        end
      end

      view("vm_host_usage")
    end

    r.get "customer-usage" do
      count = Sequel.function(:count).*
      vm_agg = customer_vm_dataset
        .group(:project_id)
        .select(
          :project_id,
          Sequel.function(:sum, :vcpus).as(:total_vcpus),
          count.filter(pg_resource_id: nil, kubernetes_cluster_id: nil, github_runner_id: nil).as(:vm_count),
          count.filter(Sequel.~(pg_resource_id: nil)).as(:postgres_count),
          count.filter(Sequel.~(kubernetes_cluster_id: nil)).as(:kubernetes_count),
          count.filter(Sequel.~(github_runner_id: nil)).as(:runner_count),
        )

      spend_agg = DB[:invoice]
        .group(:project_id)
        .select(
          :project_id,
          Sequel.function(:sum, Sequel.cast(Sequel.pg_jsonb_op(:content).get_text("cost"), :numeric)).as(:total_spend),
        )

      email_agg = customer_email_dataset

      proj = Sequel[:project]
      total_vcpus = Sequel.function(:coalesce, Sequel[:va][:total_vcpus], 0)
      total_spend = Sequel.function(:coalesce, Sequel[:sa][:total_spend], 0)

      @data = DB[:project]
        .left_join(vm_agg.as(:va), project_id: proj[:id])
        .left_join(spend_agg.as(:sa), project_id: proj[:id])
        .left_join(email_agg.as(:ea), project_id: proj[:id])
        # Only projects with attributed resources or invoices are customers.
        .exclude(Sequel[:va][:project_id] => nil, Sequel[:sa][:project_id] => nil)
        .select(
          proj[:id],
          proj[:name],
          Sequel[:ea][:email],
          proj[:reputation],
          Sequel.function(:coalesce, Sequel[:va][:vm_count], 0).as(:vm_count),
          Sequel.function(:coalesce, Sequel[:va][:postgres_count], 0).as(:postgres_count),
          Sequel.function(:coalesce, Sequel[:va][:kubernetes_count], 0).as(:kubernetes_count),
          Sequel.function(:coalesce, Sequel[:va][:runner_count], 0).as(:runner_count),
          total_vcpus.as(:total_vcpus),
          total_spend.as(:total_spend),
        )
        .order(Sequel.desc(total_vcpus), Sequel.desc(total_spend), Sequel.function(:lower, proj[:name]))
        .map do |row|
          ubid = UBID.to_ubid(row[:id])
          name = project_label(row[:name], row[:email])
          {
            "Project" => table_link(name, "/model/Project/#{ubid}"),
            "Reputation" => row[:reputation],
            "VMs" => row[:vm_count],
            "PostgreSQL" => row[:postgres_count],
            "Kubernetes" => row[:kubernetes_count],
            "Runners" => row[:runner_count],
            "Total vCPUs" => row[:total_vcpus],
            "Total Spend" => "$%.2f" % row[:total_spend],
          }
        end

      view("customer_usage")
    end

    r.get "prepayments" do
      @payment_link = typecast_params.nonempty_str("payment_link") || PREPAYMENT_PAYMENT_LINK_ID
      @data = []

      unless Config.stripe_secret_key
        flash.now["error"] = "Stripe is not configured"
        next view("prepayments")
      end

      begin
        sessions = StripeClient.checkout.sessions.list(
          {payment_link: @payment_link, status: "complete", limit: 100},
        ).auto_paging_each.to_a
      rescue Stripe::StripeError => e
        flash.now["error"] = "Failed to fetch Stripe checkout sessions: #{e.message}"
        next view("prepayments")
      end

      @data = sessions.map do |session|
        {
          "Created" => Time.at(session.created).utc.strftime("%Y-%m-%d %H:%M"),
          "Payment Intent" => session.payment_intent.to_s,
          "Customer" => session.customer.to_s,
          "Email" => session.customer_details&.email.to_s,
          "Amount" => format("%.2f", session.amount_total.to_i / 100.0),
          "Currency" => session.currency.to_s.upcase,
          "Status" => session.payment_status,
        }
      end

      view("prepayments")
    end

    r.get "unpaid-invoices" do
      unpaid = DB[:invoice].where(status: "unpaid")
      month = Sequel.function(:to_char, Sequel.function(:timezone, "UTC", :begin_time), "YYYY-MM")
      @months = unpaid.distinct.reverse(month).select_map(month)
      if (@month = typecast_params.str("month"))&.match?(/\A\d{4}-(0[1-9]|1[0-2])\z/)
        @months = (@months << @month).uniq.sort.reverse
      else
        @month = @months.first
      end

      month_invoices = Invoice.where(status: "unpaid").where(month => @month)

      now = Time.now.utc
      month_begin = Time.utc(now.year, now.month)
      usage_begin = Sequel.function(:greatest, Sequel.function(:lower, :span), month_begin)
      usage_end = Sequel.function(:coalesce, Sequel.function(:upper, :span), now)
      usage_minutes = Sequel.extract(:epoch, usage_end - usage_begin) / 60
      current_usage = Hash.new(0)
      BillingRecord
        .where(project_id: month_invoices.select(:project_id))
        .overlapping(month_begin, now)
        .select_group(:project_id, :billing_rate_id)
        .select_append(Sequel.function(:sum, :amount).as(:amount), Sequel.function(:sum, Sequel[:amount] * usage_minutes).as(:amount_minutes))
        .naked
        .each do |row|
          rate = BillingRate.from_id(row[:billing_rate_id])
          quantity = (rate["billed_by"] == "amount") ? row[:amount] : row[:amount_minutes]
          current_usage[row[:project_id]] += quantity * rate["unit_price"]
        end

      unpaid_counts = unpaid.group_and_count(:project_id)
      cost = Sequel.cast(Sequel.pg_jsonb_op(:content).get_text("cost"), :numeric)
      @data = month_invoices
        .join(unpaid_counts.as(:uc), project_id: :project_id)
        .select_all(:invoice)
        .select_append(Sequel[:uc][:count].as(:unpaid_count))
        .reverse(cost, Sequel[:invoice][:id])
        .map do |invoice|
          final_reminder = if (deadline = invoice.content["final_reminder_deadline"])
            "Deadline: #{deadline}"
          else
            table_form_button("Send Final Reminder", action: "/model/Invoice/#{invoice.ubid}/send_final_reminder", method: "post")
          end
          {
            "Invoice" => table_link(invoice.invoice_number, "/model/Invoice/#{invoice.ubid}"),
            "Name" => invoice.content.dig("billing_info", "name"),
            "Email" => invoice.content.dig("billing_info", "email"),
            "Amount" => table_cost(invoice.cost),
            "Current Usage" => table_cost(current_usage[invoice.project_id]),
            "Unpaid Invoices" => invoice[:unpaid_count],
            "Failed Charges" => invoice.content["failed_charge_attempts"]&.length || 0,
            "Charge" => table_form_button("Charge", action: "/model/Invoice/#{invoice.ubid}/charge", method: "post"),
            "Final Reminder" => final_reminder,
          }
        end

      view("unpaid_invoices")
    end

    r.on "accounts-by-ip" do
      @days = (typecast_params.pos_int("days") || 30).clamp(1, 365)
      audit_logs = DB[:account_authentication_audit_log].where(at: (Time.now - @days * 24 * 60 * 60)..)

      r.get true do
        @min_accounts = (typecast_params.pos_int("min_accounts") || 2).clamp(2, 100)

        ip = Sequel.pg_jsonb_op(:metadata).get_text("ip")
        account_ips = audit_logs
          .exclude(ip => nil)
          .distinct
          .select(ip.as(:ip), :account_id)

        count = Sequel.function(:count).*
        last_created_at = Sequel.function(:max, Sequel[:accounts][:created_at])

        @data = DB[account_ips.as(:ai)]
          .join(:accounts, id: Sequel[:ai][:account_id])
          .group(Sequel[:ai][:ip])
          .having(count >= @min_accounts)
          .select(
            Sequel[:ai][:ip],
            count.as(:account_count),
            count.filter(Sequel.~(Sequel[:accounts][:suspended_at] => nil)).as(:suspended_account_count),
            Sequel.function(:min, Sequel[:accounts][:created_at]).as(:first_created_at),
            last_created_at.as(:last_created_at),
          )
          .reverse(last_created_at)
          .map do |row|
            {
              "IP" => table_link(row[:ip], "/accounts-by-ip/#{row[:ip]}?#{to_query_string("days" => @days)}"),
              "Accounts" => row[:account_count],
              "Suspended Accounts" => row[:suspended_account_count],
              "First Account Created At" => row[:first_created_at],
              "Last Account Created At" => row[:last_created_at],
            }
          end

        view("accounts_by_ip")
      end

      r.get String do |ip|
        @ip = ip
        account_ids = audit_logs
          .where(Sequel.pg_jsonb_op(:metadata).contains(Sequel.pg_jsonb("ip" => ip)))
          .select(:account_id)

        @data = DB[:accounts]
          .where(id: account_ids)
          .reverse(:created_at)
          .select(:id, :name, :email, :created_at, :suspended_at)
          .map do |row|
            ubid = UBID.to_ubid(row[:id])
            {
              "Account" => table_link(ubid, "/model/Account/#{ubid}"),
              "Name" => row[:name],
              "Email" => row[:email],
              "Created At" => row[:created_at],
              "Suspended At" => row[:suspended_at],
            }
          end

        view("accounts_for_ip")
      end
    end

    r.post "close-admin-account" do
      login = typecast_params.nonempty_str!("login")

      begin
        CloverAdmin.rodauth.close_account(account_login: login, session: {closer: rodauth.account_from_session[:login], ip: request.ip})
      rescue Rodauth::InternalRequestError
        flash["error"] = "Unable to close admin account for #{login.inspect}."
      else
        flash["notice"] = "Admin account #{login.inspect} closed."
      end

      r.redirect "/admin-list"
    end

    r.get "presigned-certs" do
      @rows = %i[presigned_postgres_cert presigned_load_balancer_cert].freeze.map do |table|
        row = DB[table].select do
          [
            count.function.*.as(:count),
            min(:created_at).as(:min_created_at),
            max(:created_at).as(:max_created_at),
          ]
        end.single_record

        {table:, **row}
      end
      @bucket_rows = [{table: :github_repository_bucket_pool, count: GithubRepositoryBucketPool.count}]

      view("presigned_certs")
    end

    r.get "search" do
      @query = typecast_params.str!("q")
      prefix, term = @query.split(":", 2)

      terms = term&.split(",")&.map(&:strip)&.reject(&:empty?)
      if terms.nil? || terms.empty?
        flash.now["error"] = "Use prefix:term syntax to search (e.g. vm:name). Available prefixes: #{SEARCH_PREFIXES}"
        next view("search")
      end

      klass = UBID.class_for_ubid(prefix)
      columns = klass && SEARCH_QUERIES[klass.name]
      unless columns
        flash.now["error"] = "Unknown prefix: #{prefix}. Available prefixes: #{SEARCH_PREFIXES}"
        next view("search")
      end
      patterns = terms.map { "%#{klass.dataset.escape_like(it)}%" }
      ds = SEARCH_DATASETS[klass.name] || klass.dataset
      @search_results = ds.grep(columns, patterns, case_insensitive: true).limit(11).all
      if @search_results.length > 10
        @truncated = @search_results.pop
      end

      if @search_results.length == 1
        obj = @search_results.first
        r.redirect("/model/#{obj.class.name}/#{obj.ubid}")
      end

      view("search")
    end

    r.get "table-row-counts" do
      @table_row_counts = DB.loose_counts("public")
      view("table_row_counts")
    end

    r.is "register-oidc-provider" do
      r.get do
        view("register_oidc_provider")
      end

      r.post do
        nickname, config_url, client_id, client_secret = typecast_params.nonempty_str!(%w[nickname config_url client_id client_secret])
        op = OidcProvider.register(nickname, config_url, client_id:, client_secret:)
        flash["notice"] = "OidcProvider created"
        r.redirect "/model/OidcProvider/#{op.ubid}"
      end
    end

    r.root do
      if (ubid = typecast_params.ubid("id")) && (klass = UBID.class_for_ubid(ubid))
        r.redirect("/model/#{klass.name}/#{ubid}")
      elsif (uuid = typecast_params.uuid("id")) && (ubid = UBID.to_ubid(uuid)) && (klass = UBID.class_for_ubid(ubid))
        r.redirect("/model/#{klass.name}/#{ubid}")
      elsif (id = typecast_params.nonempty_str("id"))
        r.redirect("/search?q=#{Rack::Utils.escape(id)}")
      end

      @grouped_pages = Page.active
        .not_snoozed
        .reverse(:created_at, :summary)
        .non_info
        .left_join(:page_root_resource, page_id: :id)
        .to_hash_groups(:root_resource_id)
      @total_pages = @grouped_pages.flat_map(&:last).map!(&:id).uniq.size
      @snoozed_pages_count = Page.active.snoozed.non_info.count
      @classes = available_classes
      @info_pages = Page.active.not_snoozed.info.reverse(:created_at).all
      @snoozed_info_pages_count = Page.active.snoozed.info.count

      view("index")
    end

    # simplecov:disable
    if Config.test?
      # simplecov:enable
      r.get("error") { raise }
    end
  end
end

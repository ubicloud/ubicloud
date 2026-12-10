# frozen_string_literal: true

module Ubicloud
  # Ubicloud::Context instances are the root object used in Ubicloud's Ruby
  # SDK.  They provide access to the models, using the configured adapter.
  #
  # The following instance methods are defined via metaprogramming.  All
  # return instances of Ubicloud::ModelAdapter, for the related model.
  #
  # +audit_log+ :: Ubicloud::AuditLog
  # +firewall+ :: Ubicloud::Firewall
  # +github_cache_entry+ :: Ubicloud::GithubCacheEntry
  # +github_installation+ :: Ubicloud::GithubInstallation
  # +github_repository+ :: Ubicloud::GithubRepository
  # +inference_api_key+ :: Ubicloud::InferenceApiKey
  # +invoice+ :: Ubicloud::Invoice
  # +kubernetes_cluster+ :: Ubicloud::KubernetesCluster
  # +load_balancer+ :: Ubicloud::LoadBalancer
  # +machine_image+ :: Ubicloud::MachineImage
  # +postgres+ :: Ubicloud::Postgres
  # +private_subnet+ :: Ubicloud::PrivateSubnet
  # +ssh_public_key+ :: Ubicloud::SshPublicKey
  # +usage_alert+ :: Ubicloud::UsageAlert
  # +vm+ :: Ubicloud::Vm
  class Context
    def initialize(adapter)
      @adapter = adapter
      @models = {}
    end

    {
      audit_log: AuditLog,
      vm: Vm,
      postgres: Postgres,
      firewall: Firewall,
      private_subnet: PrivateSubnet,
      load_balancer: LoadBalancer,
      github_cache_entry: GithubCacheEntry,
      github_installation: GithubInstallation,
      github_repository: GithubRepository,
      inference_api_key: InferenceApiKey,
      inference_endpoint: InferenceEndpoint,
      invoice: Invoice,
      kubernetes_cluster: KubernetesCluster,
      machine_image: MachineImage,
      ssh_public_key: SshPublicKey,
      usage_alert: UsageAlert,
    }.each do |meth, model|
      define_method(meth) { @models[meth] ||= ModelAdapter.new(model, @adapter) }
    end

    MODEL_PREFIX_MAP = {
      "vm" => Vm,
      "pg" => Postgres,
      "fw" => Firewall,
      "ps" => PrivateSubnet,
      "1b" => LoadBalancer,
      "ge" => GithubCacheEntry,
      "g1" => GithubInstallation,
      "gp" => GithubRepository,
      "ak" => InferenceApiKey,
      "kc" => KubernetesCluster,
      "m1" => MachineImage,
      "sk" => SshPublicKey,
    }.freeze

    # Return a new model instance for the given id, assuming the id is properly
    # formatted.  Returns nil if the id is not properly formatted.  Does not
    # check with \Ubicloud to determine whether the object actually exists.
    def new(id)
      if id.is_a?(String) && (model = MODEL_PREFIX_MAP[id[0, 2]]) && model.id_regexp.match?(id)
        model.new(@adapter, id)
      end
    end

    # The same as #new, but checks that the object exists and you have access to it.
    def [](id)
      new(id)&.check_exists
    end
  end
end

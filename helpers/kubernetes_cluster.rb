# frozen_string_literal: true

class Clover
  def kubernetes_cluster_post(name)
    authorize("KubernetesCluster:create", @project)
    fail Validation::ValidationFailed.new({billing_info: "Project doesn't have valid billing information"}) unless @project.has_valid_payment_method?
    check_cutoff

    # The default nodepool is named after the cluster with "-np" appended,
    # and that name is also limited to 40 characters.
    if name && name.length > 37
      fail Validation::ValidationFailed.new({name: "Kubernetes cluster name must have max length 37."})
    end

    version = typecast_params.nonempty_str!("version")
    Validation.validate_kubernetes_version(version)
    cp_node_count = typecast_params.pos_int("cp_node_count", 1)
    requested_kubernetes_vcpu_count = cp_node_count * 2 # since default control plane size is standard-2

    # The deprecated worker inputs ask for a default nodepool; without them,
    # the cluster starts with none.
    if typecast_params.present?("worker_size") || typecast_params.present?("worker_nodes")
      target_node_size = typecast_params.nonempty_str!("worker_size")
      node_count = typecast_params.pos_int("worker_nodes", 1)
      node_size = Validation.validate_vm_size(target_node_size, "x64")
      requested_kubernetes_vcpu_count += node_count * node_size.vcpus
    end
    Validation.validate_vcpu_quota(@project, "KubernetesVCpu", requested_kubernetes_vcpu_count, name: node_count ? :worker_nodes : :cp_node_count)

    DB.transaction do
      kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(
        name:,
        project_id: @project.id,
        location_id: @location.id,
        cp_node_count:,
        version:,
      ).subject

      if node_count
        Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
          name: name + "-np",
          node_count:,
          kubernetes_cluster_id: kc.id,
          target_node_size:,
        )
      end
      audit_log(kc, "create")

      if api?
        Serializers::KubernetesCluster.serialize(kc, {detailed: true})
      else
        flash["notice"] = "'#{name}' will be ready in a few minutes"
        request.redirect kc
      end
    end
  end

  def fail_kubernetes_unprocessable(message)
    raise CloverError.new(422, "UnprocessableContent", message)
  end

  # Use this only for a refusal that will end once the cluster and its
  # nodepools are idle again, since it tells the client to try again.
  # A cluster or nodepool that is being deleted will never be idle
  # again, so in that case the refusal is final.
  def fail_kubernetes_busy(message)
    retry_after = 10 unless @kc.destroying? || @kn&.destroying?
    raise CloverError.new(422, "UnprocessableContent", message, retry_after:)
  end

  def kubernetes_nodepool_post(name)
    authorize("KubernetesCluster:edit", @kc.id)
    check_cutoff

    unless @kc.idle?
      fail_kubernetes_busy("Cluster is not ready to add a nodepool")
    end

    target_node_size = typecast_params.nonempty_str!("node_size")
    node_count = typecast_params.pos_int!("node_count")
    node_size = Validation.validate_vm_size(target_node_size, "x64")
    Validation.validate_vcpu_quota(@project, "KubernetesVCpu", node_count * node_size.vcpus, name: :node_count)

    if (version = typecast_params.nonempty_str("version")) && version != @kc.version
      fail Validation::ValidationFailed.new({version: "Nodepool can only be created at the cluster's version, #{@kc.version}"})
    end

    unless @kc.nodepools_dataset.where(name:).empty?
      fail Validation::ValidationFailed.new({name: "A nodepool with the name \"#{name}\" already exists in this cluster"})
    end

    kn = DB.transaction do
      kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name:, node_count:, kubernetes_cluster_id: @kc.id, target_node_size:).subject
      audit_log(kn, "create", [@kc])
      kn
    end

    if api?
      Serializers::KubernetesNodepool.serialize(kn)
    else
      flash["notice"] = "'#{name}' nodepool will be added to the cluster"
      request.redirect kn, "/overview"
    end
  end

  def kubernetes_cluster_list
    dataset = @project.kubernetes_clusters_dataset
    dataset = dataset.where(location_id: @location.id) if @location
    dataset = dataset_authorize(dataset, "KubernetesCluster:view")
    if api?
      paginated_result(dataset.eager(:location, :strand, :semaphores, services_lb: :private_subnet), Serializers::KubernetesCluster)
    else
      @kcs = dataset.all
      if @kcs.empty? && has_project_permission("KubernetesCluster:create")
        view "kubernetes-cluster/create"
      else
        view "kubernetes-cluster/index"
      end
    end
  end

  def generate_kubernetes_nodepool_options
    options = OptionTreeGenerator.new

    options.add_option(name: "name")
    options.add_option(name: "node_size", values: Option::VmSizes.select { it.visible && it.vcpus <= 16 && it.family == "standard" && it.arch == "x64" }.map(&:display_name))
    options.add_option(name: "node_count", values: (1..10).map { {value: it, display_name: "#{it} Node#{"s" unless it == 1}"} }, parent: "node_size")

    options.serialize
  end

  def generate_kubernetes_cluster_options
    options = OptionTreeGenerator.new

    options.add_option(name: "name")
    options.add_option(name: "location", values: Option.kubernetes_locations)
    options.add_option(name: "version", values: Option.selectable_kubernetes_versions)
    options.add_option(name: "cp_node_count", values: Option::KubernetesCPOptions.map(&:cp_node_count), parent: "location")
    options.add_option(name: "worker_size", values: Option::VmSizes.select { it.visible && it.vcpus <= 16 }.map { it.display_name }, parent: "location") do |location, size|
      vm_size = Option::VmSizes.find { it.display_name == size && it.arch == "x64" }
      vm_size.family == "standard"
    end
    options.add_option(name: "worker_nodes", values: (1..10).map { {value: it, display_name: "#{it} Node#{"s" unless it == 1}"} }, parent: "worker_size")

    options.serialize
  end
end

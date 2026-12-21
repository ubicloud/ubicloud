# frozen_string_literal: true

class Prog::Kubernetes::KubernetesClusterNexus < Prog::Base
  subject_is :kubernetes_cluster

  frame_reader :machine_image_version_id, :hostname_version
  frame_accessor :changed_csi_config_keys

  def self.assemble(name:, project_id:, location_id:, version: Option.selectable_kubernetes_versions.first, cp_node_count: 3, target_node_size: "standard-2", target_node_storage_size_gib: nil, machine_image_version_id: nil,
    hostname_version: Config.kubernetes_hostname_version_default)
    DB.transaction do
      unless (project = Project[project_id])
        fail "No existing project"
      end

      Validation.validate_kubernetes_name(name)
      Validation.validate_kubernetes_cp_node_count(cp_node_count)
      Validation.validate_kubernetes_location(location_id)

      ubid = KubernetesCluster.generate_ubid
      customer_firewall = Firewall.create(name: "#{ubid}-firewall", location_id:, project_id:)
      subnet = Prog::Vnet::SubnetNexus.assemble(
        project_id,
        name: "#{ubid}-subnet",
        location_id:,
        firewall_id: customer_firewall.id,
        ipv4_range_size: 16,
        # Each node hands out pod addresses from its NIC block (ubicni).
        nic_ipv4_prefix_len: 24,
      ).subject

      port_range = Sequel.pg_range(0..65535)
      intra_subnet_rules = [
        {cidr: subnet.net4.to_s, port_range:, protocol: "tcp"},
        {cidr: subnet.net4.to_s, port_range:, protocol: "udp"},
        {cidr: subnet.net6.to_s, port_range:, protocol: "tcp"},
        {cidr: subnet.net6.to_s, port_range:, protocol: "udp"},
      ]

      # Internal control plane node firewall, will be directly attached to kubernetes control plane VMs
      internal_cp_vm_firewall = Firewall.create(name: "#{ubid}-cp-vm-firewall", location_id:, description: "Kubernetes control plane node internal firewall", project_id: Config.kubernetes_service_project_id)
      internal_cp_vm_firewall.replace_firewall_rules(
        Config.control_plane_outbound_cidrs.map { {cidr: it, port_range: Sequel.pg_range(22..22)} } + [
          {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(443..443)},
          {cidr: "::/0", port_range: Sequel.pg_range(443..443)},
        ] + intra_subnet_rules,
      )

      # Internal worker node firewall, will be directly attached to kubernetes worker VMs
      internal_worker_vm_firewall = Firewall.create(name: "#{ubid}-worker-vm-firewall", location_id:, description: "Kubernetes worker node internal firewall", project_id: Config.kubernetes_service_project_id)
      internal_worker_vm_firewall.replace_firewall_rules(
        Config.control_plane_outbound_cidrs.map { {cidr: it, port_range: Sequel.pg_range(22..22)} } + intra_subnet_rules,
      )

      id = ubid.to_uuid
      kubernetes_cluster = KubernetesCluster.create_with_id(id, name:, version:, cp_node_count:, location_id:, target_node_size:, target_node_storage_size_gib:, project_id: project.id, private_subnet_id: subnet.id)

      Strand.create_with_id(kubernetes_cluster, prog: "Kubernetes::KubernetesClusterNexus", label: "start", stack: [{"machine_image_version_id" => machine_image_version_id, "hostname_version" => hostname_version}])
    end
  end

  def before_destroy
    kubernetes_cluster.active_billing_records.each(&:finalize)
  end

  def billing_rate_for(type, family)
    BillingRate.from_resource_properties(type, family, kubernetes_cluster.location.name)
  end

  label def start
    register_deadline("wait", 120 * 60, message: "finish provisioning")
    Prog::Kubernetes::EtcdBackupNexus.assemble(kubernetes_cluster.id)
    incr_install_metrics_server
    incr_install_prometheus_rbac
    incr_sync_worker_mesh
    incr_install_csi
    incr_sync_csi_config
    incr_sync_internal_dns_config
    incr_sync_kubeconfig
    hop_create_load_balancers
  end

  label def create_load_balancers
    domain = (hostname_version == 2) ? Config.kubernetes_service_hostname_v2 : Config.kubernetes_service_hostname
    custom_hostname_dns_zone_id = DnsZone[name: domain]&.id
    custom_apiserver_hostname_prefix = if custom_hostname_dns_zone_id
      "#{kubernetes_cluster.name}-apiserver-#{kubernetes_cluster.ubid.to_s[-5...]}"
    end

    custom_services_hostname_prefix = if custom_hostname_dns_zone_id
      "#{kubernetes_cluster.name}-services-#{kubernetes_cluster.ubid.to_s[-5...]}"
    end

    api_server_lb = Prog::Vnet::LoadBalancerNexus.assemble(
      kubernetes_cluster.private_subnet_id,
      name: kubernetes_cluster.apiserver_load_balancer_name,
      algorithm: "hash_based",
      src_port: 443,
      dst_port: 6443,
      health_check_endpoint: "/healthz",
      health_check_protocol: "tcp",
      custom_hostname_dns_zone_id:,
      custom_hostname_prefix: custom_apiserver_hostname_prefix,
    ).subject

    services_lb = Prog::Vnet::LoadBalancerNexus.assemble_with_multiple_ports(
      kubernetes_cluster.private_subnet_id,
      ports: [],
      name: kubernetes_cluster.services_load_balancer_name,
      algorithm: "hash_based",
      health_check_endpoint: "/",
      health_check_protocol: "tcp",
      custom_hostname_dns_zone_id:,
      custom_hostname_prefix: custom_services_hostname_prefix,
    ).subject

    kubernetes_cluster.update(api_server_lb_id: api_server_lb.id, services_lb_id: services_lb.id)

    services_lb.dns_zone&.insert_record(record_name: "*.#{services_lb.hostname}.", type: "CNAME", ttl: 3600, data: "#{services_lb.hostname}.")

    hop_bootstrap_control_plane_nodes
  end

  label def bootstrap_control_plane_nodes
    nap 5 unless kubernetes_cluster.endpoint

    KubernetesNodepool.incr_start_bootstrapping(kubernetes_cluster.nodepools_dataset.select(:id)) if kubernetes_cluster.nodes_dataset.count == 1

    hop_wait_nodes if kubernetes_cluster.nodes.count >= kubernetes_cluster.cp_node_count

    bud Prog::Kubernetes::ProvisionKubernetesNode, {"subject_id" => kubernetes_cluster.id, "machine_image_version_id" => machine_image_version_id}

    hop_wait_control_plane_node
  end

  label def wait_control_plane_node
    reap(:bootstrap_control_plane_nodes)
  end

  label def wait_nodes
    nap 60 unless Strand.where(id: kubernetes_cluster.nodepools_dataset.select(:id)).exclude(label: "wait").empty?
    hop_wait
  end

  label def update_billing_records
    decr_update_billing_records

    desired_records = kubernetes_cluster
      .all_nodes
      .reject(&:retire_set?)
      .flat_map(&:billing_records)
      .tally

    existing_records = kubernetes_cluster.active_billing_records.map do |record|
      {
        type: record.billing_rate["resource_type"],
        family: record.billing_rate["resource_family"],
        amount: record.amount,
      }
    end.tally

    desired_records.each do |record, want|
      have = existing_records[record] || 0
      (want - have).times do
        BillingRecord.create(
          project_id: kubernetes_cluster.project_id,
          resource_id: kubernetes_cluster.id,
          resource_name: kubernetes_cluster.name,
          billing_rate_id: billing_rate_for(record[:type], record[:family])["id"],
          amount: record[:amount],
        )
      end
    end

    existing_records.each do |record, have|
      want = desired_records[record] || 0
      next unless (surplus = have - want) > 0

      br = billing_rate_for(record[:type], record[:family])
      kubernetes_cluster
        .active_billing_records_dataset
        .where(billing_rate_id: br["id"], amount: record[:amount])
        .reverse(Sequel.function(:lower, :span))
        .limit(surplus)
        .all do |r|
        r.finalize
      end
    end

    hop_wait
  end

  CERT_RENEWAL_WINDOW = 60 * 24 * 60 * 60

  def cp_node_renewal_in_flight?
    cp_nodes = kubernetes_cluster.nodes
    cp_nodes.any? { |n| n.state == "renewing_certs" } ||
      Semaphore.where(strand_id: cp_nodes.map(&:id), name: "renew_certs").any?
  end

  def renew_expiring_cp_certs
    nap 30 if cp_node_renewal_in_flight?
    expiring = kubernetes_cluster.nodes.find { |n| n.cert_expire_at < Time.now + CERT_RENEWAL_WINDOW }
    if expiring
      expiring.incr_renew_certs
      nap 30
    end
  end

  label def wait
    when_sync_kubernetes_services_set? do
      hop_sync_kubernetes_services
    end

    when_upgrade_set? do
      hop_upgrade
    end

    when_install_metrics_server_set? do
      hop_install_metrics_server
    end

    when_sync_worker_mesh_set? do
      hop_sync_worker_mesh
    end

    when_install_csi_set? do
      hop_install_csi
    end

    when_sync_csi_config_set? do
      hop_sync_csi_config
    end

    when_install_prometheus_rbac_set? do
      hop_install_prometheus_rbac
    end

    when_update_billing_records_set? do
      hop_update_billing_records
    end

    when_sync_internal_dns_config_set? do
      hop_sync_internal_dns_config
    end

    when_sync_kubeconfig_set? do
      hop_sync_kubeconfig
    end

    when_upgrade_nodepools_set? do
      nap 30 if kubernetes_cluster.nodepools(eager: [:strand, :semaphores]).any?(&:upgrading?)

      if (nodepool = kubernetes_cluster.nodepools.find(&:upgrade_requested_set?))
        nodepool.decr_upgrade_requested
        nodepool.incr_upgrade
        nap 30
      end

      decr_upgrade_nodepools
    end

    renew_expiring_cp_certs

    nap 6 * 60 * 60
  end

  label def sync_kubernetes_services
    decr_sync_kubernetes_services
    kubernetes_cluster.client.sync_kubernetes_services
    hop_wait
  end

  label def upgrade
    decr_upgrade

    node_to_upgrade = kubernetes_cluster.nodes.find do |node|
      node_version = kubernetes_cluster.client(session: node.sshable.connect).version
      node_minor_version = node_version.match(/^v\d+\.(\d+)$/)&.captures&.first&.to_i
      cluster_minor_version = kubernetes_cluster.version.match(/^v\d+\.(\d+)$/).captures.first.to_i

      unless node_minor_version
        Prog::PageNexus.assemble(
          "Invalid version format for #{node.name} of cluster #{kubernetes_cluster.ubid}",
          ["K8sInvalidVersion", kubernetes_cluster.ubid, node.name],
          node.ubid,
          resource_id: node.id,
          extra_data: {node_version:, cluster_version: kubernetes_cluster.version},
        )
        next false
      end

      node_minor_version == cluster_minor_version - 1
    end

    hop_wait unless node_to_upgrade

    bud Prog::Kubernetes::UpgradeKubernetesNode, {"old_node_id" => node_to_upgrade.id}
    hop_wait_upgrade
  end

  label def wait_upgrade
    reap(:upgrade)
  end

  label def install_prometheus_rbac
    decr_install_prometheus_rbac

    kubernetes_cluster.client.kubectl("apply -f /home/ubi/kubernetes/lib/prometheus-rbac.yaml")
    KubernetesNode.incr_configure_metrics(kubernetes_cluster.nodes_dataset.select(:id))

    hop_wait
  end

  label def install_metrics_server
    decr_install_metrics_server

    vm = kubernetes_cluster.cp_vms.first
    case vm.sshable.d_check("install_metrics_server")
    when "Succeeded"
      Clog.emit("Metrics server is installed")
      hop_wait
    when "NotStarted"
      vm.sshable.d_run("install_metrics_server", "kubernetes/bin/install-metrics-server")
      nap 30
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("METRICS SERVER INSTALLATION FAILED")
      nap 65536
    end

    nap 65536
  end

  label def sync_worker_mesh
    decr_sync_worker_mesh

    key_pairs = kubernetes_cluster.worker_mesh_nodes.map do |node|
      {vm: node.vm, ssh_key: SshKey.generate}
    end

    public_keys = key_pairs.map { |kp| kp[:ssh_key].public_key }
    public_keys << Config.operator_ssh_public_keys if Config.operator_ssh_public_keys
    key_pairs.each do |kp|
      vm = kp[:vm]
      # The CSI driver can read the key at any time, so replace it by rename.
      vm.sshable.cmd("cd ~/.ssh && umask 077 && tee id_ecdsa.new > /dev/null && test -s id_ecdsa.new && sync id_ecdsa.new && mv id_ecdsa.new id_ecdsa && ln -sf id_ecdsa id_ed25519.new && mv id_ed25519.new id_ed25519", stdin: kp[:ssh_key].private_key)
      all_keys_str = ([vm.sshable.keys.first.public_key] + public_keys).join("\n") + "\n"
      vm.sshable.write_file("/home/ubi/.ssh/authorized_keys", all_keys_str, user: :current)
    end

    hop_wait
  end

  label def install_csi
    decr_install_csi
    kubernetes_cluster.client.kubectl("apply -f kubernetes/manifests/ubicsi")
    hop_wait
  end

  label def sync_csi_config
    decr_sync_csi_config

    client = kubernetes_cluster.client
    desired = kubernetes_cluster.rendered_csi_config
    live = client.kubectl("-n ubicsi get cm ubicsi-config -ojson --ignore-not-found")
    live_data = live.empty? ? {}.freeze : JSON.parse(live).fetch("data", {}.freeze)
    hop_wait if live_data == desired

    config_map = {
      "apiVersion" => "v1",
      "kind" => "ConfigMap",
      "metadata" => {"name" => "ubicsi-config", "namespace" => "ubicsi"},
      "data" => desired,
    }
    client.kubectl("apply -f -", stdin: YAML.dump(config_map))

    self.changed_csi_config_keys = desired.keys.reject { live_data[it] == desired[it] }
    hop_restart_csi_workloads
  end

  label def restart_csi_workloads
    client = kubernetes_cluster.client
    workloads = changed_csi_config_keys.map { Validation::CsiConfigValidator.workload(it) }

    if workloads.include?(:nodeplugin)
      client.kubectl("-n ubicsi rollout restart daemonset/ubicsi-nodeplugin")
    end

    if workloads.include?(:provisioner)
      client.kubectl("-n ubicsi rollout restart deployment/ubicsi-provisioner")
    end

    self.changed_csi_config_keys = nil
    hop_wait
  end

  label def sync_kubeconfig
    decr_sync_kubeconfig
    kubernetes_cluster.update(kubeconfig: kubernetes_cluster.generate_kubeconfig)
    hop_wait
  end

  # Dynamically injects static hosts DNS records for K8s nodes into CoreDNS Corefile after the kubernetes plugin block,
  # then updates and replaces the kube-system/coredns ConfigMap to apply the changes.
  label def sync_internal_dns_config
    decr_sync_internal_dns_config

    dns_records = kubernetes_cluster.all_functional_nodes(eager: {vm: :nics}).flat_map { |n| ["#{n.vm.private_ipv4} #{n.name}", "#{n.vm.private_ipv6} #{n.name}"] }

    client = kubernetes_cluster.client
    coredns_configmap = YAML.load(client.kubectl("-n kube-system get cm coredns -oyaml"))
    unless (corefile = coredns_configmap.dig("data", "Corefile"))
      # Customers may have deleted this entry or have custom tunings.
      # We will ignore such cases and return early.
      hop_wait
    end

    # Remove existing Ubicloud hosts block if present (matches full block with comments)
    # Example matched block (with ~8-space indent for contents):
    #     hosts {
    #         # Ubicloud Hosts
    #         10.39.0.5 kcg0zevswgsp6hqepg9de83wwq-nz1df
    #         10.39.0.9 knbvkn6c55gt1mfhab6znfv4j5-ukgtf
    #         # End Ubicloud Hosts
    #         fallthrough
    #     }
    corefile.gsub!(/^\s*hosts\s*\{\s*\n(?:\s*# Ubicloud Hosts\n)?(?:\s*        .*\n)*?\s*(?:# End Ubicloud Hosts\n)?\s*        fallthrough\s*\n\s*\}\s*$/m, "")
    lines = corefile.split("\n")

    # The new block should be right after the kubernetes block, so we aim to find the block and insert
    # after the block ends
    kubernetes_block_start = lines.find_index { |l| l.strip.end_with?("{") && l.include?("kubernetes") }
    fail "Kubernetes block not found." unless kubernetes_block_start

    end_idx = lines[(kubernetes_block_start + 1)..].find_index { |l| l.strip.end_with?("}") }
    fail "Closing brace not found." unless end_idx
    kubernetes_block_end = kubernetes_block_start + 1 + end_idx

    # Build new hosts block with comment markers for future idempotency (split records for proper indentation)
    hosts_lines = <<~HOSTS
    hosts {
        # Ubicloud Hosts
#{dns_records.map { |l| "        #{l}" }.join("\n")}
        # End of Ubicloud Hosts
        fallthrough
    }
    HOSTS
    new_lines = lines[0...kubernetes_block_end + 1] + hosts_lines.split("\n") + lines[kubernetes_block_end + 1..]
    new_corefile = new_lines.join("\n")
    coredns_configmap["data"]["Corefile"] = new_corefile
    client.kubectl("replace -f -", stdin: YAML.dump(coredns_configmap))

    hop_wait
  end

  label def destroy
    reap do
      decr_destroy

      kubernetes_cluster.kubernetes_etcd_backup&.incr_destroy

      kubernetes_cluster.nodes.each do |node|
        Page.from_tag_parts("K8sInvalidVersion", kubernetes_cluster.ubid, node.name)&.incr_resolve
        node.incr_destroy
      end
      kubernetes_cluster.nodepools.each(&:incr_destroy)

      nap 5 unless kubernetes_cluster.nodepools.empty? &&
        kubernetes_cluster.nodes.empty? &&
        kubernetes_cluster.cp_vms.empty? &&
        kubernetes_cluster.worker_vms.empty? &&
        kubernetes_cluster.kubernetes_etcd_backup.nil?

      kubernetes_cluster.private_subnet.incr_destroy_if_only_used_internally(
        ubid: kubernetes_cluster.ubid,
        vm_ids: [],
      )

      if (services_lb = kubernetes_cluster.services_lb)
        services_lb.dns_zone&.delete_record(record_name: "*.#{services_lb.hostname}.")
        services_lb.incr_destroy
      end
      kubernetes_cluster.api_server_lb&.incr_destroy

      kubernetes_cluster.internal_cp_vm_firewall.destroy
      kubernetes_cluster.internal_worker_vm_firewall.destroy

      kubernetes_cluster.destroy
      pop "kubernetes cluster is deleted"
    end
  end
end

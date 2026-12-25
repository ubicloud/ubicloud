# frozen_string_literal: true

class Prog::Kubernetes::ProvisionKubernetesNode < Prog::Base
  subject_is :kubernetes_cluster

  frame_reader :nodepool_id, :machine_image_version_id
  frame_accessor :node_id, :no_bundler_install

  def node
    @node ||= KubernetesNode[node_id]
  end

  def kubernetes_nodepool
    return @kubernetes_nodepool if defined?(@kubernetes_nodepool)
    @kubernetes_nodepool = KubernetesNodepool[nodepool_id]
  end

  def vm
    @vm ||= node.vm
  end

  # We need to create a random ula cidr for the cluster services subnet with
  # a NetMask of /108
  # For reference read here:
  # https://github.com/kubernetes/kubernetes/blob/44c230bf5c321056e8bc89300b37c497f464f113/cmd/kubeadm/app/constants/constants.go#L251-L255
  # This is an excerpt from the link:
  # MaximumBitsForServiceSubnet defines maximum possible size of the service subnet in terms of bits.
  # For example, if the value is 20, then the largest supported service subnet is /12 for IPv4 and /108 for IPv6.
  # Note however that anything in between /108 and /112 will be clamped to /112 due to the limitations of the underlying allocation logic.
  # MaximumBitsForServiceSubnet = 20
  def random_ula_cidr
    random_bytes = 0xfd.chr + SecureRandom.bytes(13)
    high_bits = random_bytes[0...8].unpack1("Q>")
    low_bits = (random_bytes[8...14] + "\x00\x00").unpack1("Q>")
    network_address = NetAddr::IPv6.new((high_bits << 64) | low_bits)
    NetAddr::IPv6Net.new(network_address, NetAddr::Mask128.new(108))
  end

  def before_run
    if kubernetes_cluster.strand.label == "destroy" && strand.label != "destroy"
      hop_destroy
    end
  end

  label def start
    register_deadline(nil, 20 * 60, message: "finish provisioning node")
    hop_create_node
  end

  label def create_node
    if kubernetes_nodepool && kubernetes_nodepool.kubernetes_cluster_id != kubernetes_cluster.id
      fail "nodepool #{kubernetes_nodepool.ubid} does not belong to cluster #{kubernetes_cluster.ubid}"
    end

    name, vm_size, storage_size_gib = if kubernetes_nodepool
      ["#{kubernetes_nodepool.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
        kubernetes_nodepool.target_node_size,
        kubernetes_nodepool.target_node_storage_size_gib]
    else
      ["#{kubernetes_cluster.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
        kubernetes_cluster.target_node_size,
        kubernetes_cluster.target_node_storage_size_gib]
    end

    if storage_size_gib || machine_image_version_id
      storage_volumes = [{encrypted: true, size_gib: storage_size_gib, machine_image_version_id:}.compact]
    end

    boot_image = "kubernetes-#{(kubernetes_nodepool || kubernetes_cluster).version.tr(".", "_")}"

    node = Prog::Kubernetes::KubernetesNodeNexus.assemble(
      Config.kubernetes_service_project_id,
      sshable_unix_user: "ubi",
      name:,
      location_id: kubernetes_cluster.location.id,
      size: vm_size,
      storage_volumes:,
      boot_image:,
      enable_ip4: true,
      kubernetes_cluster_id: kubernetes_cluster.id,
      kubernetes_nodepool_id: kubernetes_nodepool&.id,
    ).subject
    vm = node.vm

    self.node_id = node.id
    self.no_bundler_install = true if vm.vm_storage_volumes_dataset.first(boot: true).machine_image_version_id

    unless kubernetes_nodepool
      kubernetes_cluster.api_server_lb.add_vm(vm)
    end

    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    nap 5 unless vm.strand.label == "wait"

    nft_rules = <<~NFT
      #!/usr/sbin/nft -f
      flush ruleset

      table ip nat {
        chain postrouting {
          type nat hook postrouting priority 100;
          ip saddr #{vm.user_nic.private_ipv4} oifname "ens3" masquerade
        }
      }

      table ip6 pod_access {
        chain ingress_egress_control {
          type filter hook forward priority filter; policy drop;
          # allow access to the vm itself in order to not break the normal functionality of Clover and SSH
          ip6 daddr #{vm.ip6} ct state established,related,new counter accept
          ip6 saddr #{vm.ip6} ct state established,related,new counter accept

          # not allow new connections from internet but allow new connections from inside
          ip6 daddr #{vm.ephemeral_net6} ct state established,related counter accept
          ip6 saddr #{vm.ephemeral_net6} ct state established,related,new counter accept

          # used for internal private ipv6 communication between pods
          ip6 saddr #{kubernetes_cluster.private_subnet.net6} ct state established,related,new counter accept
          ip6 daddr #{kubernetes_cluster.private_subnet.net6} ct state established,related,new counter accept
        }
      }

      # pod netns keep net.mptcp.enabled=1, so strip MPTCP from incoming SYNs (CVE-2026-98432)
      table inet strip_mptcp {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          tcp flags syn tcp option mptcp exists reset tcp option mptcp
        }
      }
    NFT
    vm.sshable.cmd("sudo tee /etc/nftables.conf > /dev/null", stdin: nft_rules)
    vm.sshable.cmd("sudo systemctl enable --now nftables")

    # Node.js and newer Go releases listen on Multipath TCP when the kernel
    # supports it, but nothing here depends on it. MPTCP listeners are a
    # remote path to CVE-2026-98432, so that exposure costs more than it
    # gives. Turn MPTCP off and let them fall back to plain TCP. This only
    # narrows the exposure: a patched kernel is the fix.
    vm.sshable.cmd("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n")
    vm.sshable.cmd("sudo sysctl --system")
    vm.sshable.cmd "sudo systemctl enable --now kubelet"

    if kubernetes_nodepool.nil? && Config.operator_ssh_public_keys
      all_keys_str = "#{vm.sshable.keys.map(&:public_key).join("\n")}\n#{Config.operator_ssh_public_keys}\n"
      vm.sshable.write_file("/home/ubi/.ssh/authorized_keys", all_keys_str, user: :current)
    end

    bud Prog::BootstrapRhizome, {"target_folder" => "kubernetes", "subject_id" => vm.id, "user" => "ubi", "no_bundler_install" => no_bundler_install}.compact

    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(:assign_role)
  end

  label def assign_role
    hop_join_worker if kubernetes_nodepool

    hop_init_cluster if kubernetes_cluster.nodes.count == 1

    hop_join_control_plane
  end

  label def init_cluster
    state = vm.sshable.d_check("init_kubernetes_cluster")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeInitClusterFailed", node.ubid)&.incr_resolve
      hop_wait_api_server_lb
    when "NotStarted"
      params = {
        node_name: vm.name,
        cluster_name: kubernetes_cluster.name,
        lb_hostname: kubernetes_cluster.endpoint,
        port: "443",
        private_subnet_cidr4: kubernetes_cluster.private_subnet.net4,
        private_subnet_cidr6: kubernetes_cluster.private_subnet.net6,
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
        service_subnet_cidr6: random_ula_cidr,
      }
      vm.sshable.d_run("init_kubernetes_cluster", "/home/ubi/kubernetes/bin/init-cluster", stdin: JSON.generate(params), log: false)
      nap 30
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("init kubernetes cluster failed", {logs: vm.sshable.d_logs("init_kubernetes_cluster")})
      Prog::PageNexus.assemble(
        "init kubernetes cluster failed on node #{node.ubid}",
        ["KubernetesNodeInitClusterFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def wait_api_server_lb
    kubernetes_cluster.client.kubectl("get --raw=/healthz")
    hop_install_cni
  rescue RuntimeError
    nap 5
  end

  label def join_control_plane
    state = vm.sshable.d_check("join_control_plane")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeJoinControlPlaneFailed", node.ubid)&.incr_resolve
      hop_install_cni
    when "NotStarted"
      cp_sshable = kubernetes_cluster.sshable
      params = {
        is_control_plane: true,
        node_name: vm.name,
        endpoint: "#{kubernetes_cluster.endpoint}:443",
        join_token: cp_sshable.cmd("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).chomp,
        certificate_key: cp_sshable.cmd("sudo kubeadm init phase upload-certs --upload-certs", log: false)[/certificate key:\n(.*)/, 1],
        discovery_token_ca_cert_hash: cp_sshable.cmd("sudo kubeadm token create --print-join-command", log: false)[/discovery-token-ca-cert-hash (\S+)/, 1],
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
      }
      vm.sshable.d_run("join_control_plane", "kubernetes/bin/join-node", stdin: JSON.generate(params), log: false)
      nap 15
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("join cp node to cluster failed", {logs: vm.sshable.d_logs("join_control_plane")})
      Prog::PageNexus.assemble(
        "join cp node to cluster failed on node #{node.ubid}",
        ["KubernetesNodeJoinControlPlaneFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def join_worker
    state = vm.sshable.d_check("join_worker")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeJoinWorkerFailed", node.ubid)&.incr_resolve
      hop_install_cni
    when "NotStarted"
      cp_sshable = kubernetes_cluster.sshable
      params = {
        is_control_plane: false,
        node_name: vm.name,
        endpoint: "#{kubernetes_cluster.endpoint}:443",
        join_token: cp_sshable.cmd("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).tr("\n", ""),
        discovery_token_ca_cert_hash: cp_sshable.cmd("sudo kubeadm token create --print-join-command", log: false)[/discovery-token-ca-cert-hash (\S+)/, 1],
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
        node_labels: {"ubicloud.com/nodepool" => kubernetes_nodepool.ubid},
      }
      vm.sshable.d_run("join_worker", "kubernetes/bin/join-node", stdin: JSON.generate(params), log: false)
      nap 15
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("join worker node to cluster failed", {logs: vm.sshable.d_logs("join_worker")})
      Prog::PageNexus.assemble(
        "join worker node to cluster failed on node #{node.ubid}",
        ["KubernetesNodeJoinWorkerFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def install_cni
    cni_config = <<CONFIG
{
  "cniVersion": "1.0.0",
  "name": "ubicni-network",
  "plugins": [
    {
      "type": "ubicni",
      "ranges":{
          "subnet_ipv6": "#{NetAddr::IPv6Net.new(vm.ephemeral_net6.network, NetAddr::Mask128.new(vm.ephemeral_net6.netmask.prefix_len + 1))}",
          "subnet_ula_ipv6": "#{vm.user_nic.private_ipv6}",
          "subnet_ipv4": "#{vm.user_nic.private_ipv4}"
      }
    },
    {
      "type": "portmap",
      "capabilities": {"portMappings": true}
    }
  ]
}
CONFIG
    vm.sshable.cmd("sudo tee /etc/cni/net.d/ubicni-config.conflist", stdin: cni_config)
    hop_approve_new_csr
  end

  label def approve_new_csr
    approved_csr = kubernetes_cluster.client.get_csr(node.name, csr_status: "Approved")
    if approved_csr.empty?
      pending_csr = kubernetes_cluster.client.get_csr(node.name, csr_status: "Pending")
      nap 5 if pending_csr.empty?
      kubernetes_cluster.client.approve_csr(pending_csr)
    end
    kubernetes_cluster.incr_sync_internal_dns_config
    kubernetes_cluster.incr_sync_worker_mesh
    kubernetes_cluster.incr_update_billing_records
    node.incr_configure_metrics
    pop({node_id: node.id})
  end

  label def destroy
    if node_id
      node_ubid = UBID.to_ubid(node_id)
      %w[KubernetesNodeInitClusterFailed KubernetesNodeJoinControlPlaneFailed KubernetesNodeJoinWorkerFailed].each do
        Page.from_tag_parts(it, node_ubid)&.incr_resolve
      end
    end

    pop "provisioning canceled"
  end
end

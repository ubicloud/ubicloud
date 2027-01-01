# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Kubernetes::ProvisionKubernetesNode do
  subject(:prog) { described_class.new(st) }

  let(:st) do
    Strand.create(prog: "Kubernetes::ProvisionKubernetesNode", label: "start", stack: [{"subject_id" => _kubernetes_cluster.id, "node_id" => node.id}])
  end

  let(:project) {
    Project.create(name: "default")
  }

  let(:kubernetes_cluster) { prog.kubernetes_cluster }

  let(:_kubernetes_cluster) {
    kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "k8scluster",
      version: Option.selectable_kubernetes_versions.first,
      cp_node_count: 3,
      location_id: Location::HETZNER_FSN1_ID,
      project_id: project.id,
      target_node_size: "standard-4",
      target_node_storage_size_gib: 37,
    ).subject

    lb = LoadBalancer.create(private_subnet_id: kc.private_subnet_id, name: "somelb", health_check_endpoint: "/foo", project_id: Config.kubernetes_service_project_id)
    LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 123, dst_port: 456)
    Prog::Kubernetes::KubernetesNodeNexus.assemble(
      project.id,
      sshable_unix_user: "ubi",
      name: "cp-node",
      location_id: Location::HETZNER_FSN1_ID,
      size: "standard-4",
      storage_volumes: [{encrypted: true, size_gib: 40}],
      boot_image: Option.selectable_kubernetes_versions.first,
      enable_ip4: true,
      kubernetes_cluster_id: kc.id,
    )
    kc.update(api_server_lb_id: lb.id)
  }

  let(:node) {
    nic = Prog::Vnet::NicNexus.assemble(_kubernetes_cluster.private_subnet_id, ipv4_addr: "172.19.145.64/26", ipv6_addr: "fd40:1a0a:8d48:182a::/79").subject
    vm = Prog::Vm::Nexus.assemble_with_sshable(Config.kubernetes_service_project_id, name: "test-vm", private_subnet_id: _kubernetes_cluster.private_subnet_id, nic_id: nic.id).subject
    vm.update(ephemeral_net6: "2001:db8:85a3:73f2:1c4a::/79", created_at: Time.now - 1)
    KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: _kubernetes_cluster.id)
  }

  let(:kubernetes_nodepool) { Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "k8stest-np", node_count: 2, kubernetes_cluster_id: _kubernetes_cluster.id, target_node_size: "standard-8", target_node_storage_size_gib: 78).subject }

  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(project.id)
  end

  describe "#random_ula_cidr" do
    it "returns a /108 subnet" do
      cidr = prog.random_ula_cidr
      expect(cidr.netmask.prefix_len).to eq(108)
    end

    it "returns an address in the fd00::/8 range" do
      cidr = prog.random_ula_cidr
      ula_range = NetAddr::IPv6Net.parse("fd00::/8")
      expect(ula_range.cmp(cidr)).to be(-1)
    end
  end

  describe "#node" do
    it "finds the right node" do
      node = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kubernetes_cluster.id)
      refresh_frame(prog, new_values: {"node_id" => node.id})
      expect(prog.node).to eq(node)
    end
  end

  describe "#before_run" do
    it "destroys itself if the kubernetes cluster is getting deleted" do
      prog.kubernetes_cluster.strand.update(label: "something")
      prog.before_run # Nothing happens

      prog.kubernetes_cluster.strand.label = "destroy"
      expect { prog.before_run }.to hop("destroy")

      prog.strand.label = "destroy"
      prog.before_run # Nothing happens
    end
  end

  describe "#start" do
    it "registers the deadline and hops to create_node" do
      expect { prog.start }.to hop("create_node")
      expect(Time.new(prog.strand.stack.first["deadline_at"])).to be_within(60).of(Time.now + 20 * 60)
    end
  end

  describe "#create_node" do
    it "creates a control plane node and hops if a nodepool is not given" do
      expect(prog.kubernetes_nodepool).to be_nil
      expect(kubernetes_cluster.nodes.count).to eq(2)

      expect { prog.create_node }.to hop("bootstrap_rhizome")
      kubernetes_cluster.reload

      expect(kubernetes_cluster.nodes.count).to eq(3)

      new_vm = kubernetes_cluster.cp_vms_dataset.first(name: /#{kubernetes_cluster.ubid}-/)
      expect(new_vm.sshable).not_to be_nil
      expect(new_vm.vcpus).to eq(4)
      expect(new_vm.strand.stack.first["storage_volumes"].first["size_gib"]).to eq(37)
      expect(new_vm.boot_image).to eq("kubernetes-#{Option.selectable_kubernetes_versions.first.tr(".", "_")}")
    end

    it "creates a worker node and hops if a nodepool is given" do
      refresh_frame(prog, new_values: {"nodepool_id" => kubernetes_nodepool.id})

      expect { prog.create_node }.to hop("bootstrap_rhizome")
        .and change { kubernetes_nodepool.reload.nodes.count }.from(0).to(1)

      new_vm = kubernetes_nodepool.nodes.last.vm
      expect(new_vm.name).to start_with("#{kubernetes_nodepool.ubid}-")
      expect(new_vm.sshable).not_to be_nil
      expect(new_vm.vcpus).to eq(8)
      expect(new_vm.strand.stack.first["storage_volumes"].first["size_gib"]).to eq(78)
      expect(new_vm.boot_image).to eq("kubernetes-#{Option.selectable_kubernetes_versions.first.tr(".", "_")}")
    end

    it "boots worker nodes with the nodepool version image" do
      kubernetes_nodepool.update(version: Option.kubernetes_versions[1])
      refresh_frame(prog, new_values: {"nodepool_id" => kubernetes_nodepool.id})

      expect { prog.create_node }.to hop("bootstrap_rhizome")

      new_vm = kubernetes_nodepool.reload.nodes.last.vm
      expect(new_vm.boot_image).to eq("kubernetes-#{Option.kubernetes_versions[1].tr(".", "_")}")
    end

    it "records that the bundler install can be skipped when the node boots from a machine image" do
      metal = create_machine_image_version_metal(name: "kubernetes-#{Option.selectable_kubernetes_versions.first.tr(".", "_")}", set_latest_version: true)
      allow(Config).to receive(:machine_images_service_project_id).and_return(metal.machine_image_version.machine_image.project_id)

      expect { prog.create_node }.to hop("bootstrap_rhizome")

      expect(prog.strand.stack.first["no_bundler_install"]).to be true
    end

    it "fails if the given nodepool does not belong to the cluster" do
      other_cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "other-cluster", version: Option.selectable_kubernetes_versions.first, cp_node_count: 1, location_id: Location::HETZNER_FSN1_ID, project_id: project.id, target_node_size: "standard-4").subject
      other_nodepool = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "other-np", node_count: 1, kubernetes_cluster_id: other_cluster.id, target_node_size: "standard-2").subject
      refresh_frame(prog, new_values: {"nodepool_id" => other_nodepool.id})

      expect { prog.create_node }.to raise_error(RuntimeError, "nodepool #{other_nodepool.ubid} does not belong to cluster #{kubernetes_cluster.ubid}")
    end

    it "assigns the default storage size if not specified" do
      kubernetes_cluster.update(target_node_storage_size_gib: nil)

      expect(kubernetes_cluster.nodes.count).to eq(2)

      expect { prog.create_node }.to hop("bootstrap_rhizome")
      kubernetes_cluster.reload

      expect(kubernetes_cluster.nodes.count).to eq(3)

      new_vm = kubernetes_cluster.cp_vms_dataset.first(name: /#{kubernetes_cluster.ubid}-/)
      expect(new_vm.strand.stack.first["storage_volumes"].first["size_gib"]).to eq 80
    end
  end

  describe "#bootstrap_rhizome" do
    let(:expected_nft_rules) do
      <<~NFT
        #!/usr/sbin/nft -f
        flush ruleset

        table ip nat {
          chain postrouting {
            type nat hook postrouting priority 100;
            ip saddr 172.19.145.64/26 oifname "ens3" masquerade
          }
        }

        table ip6 pod_access {
          chain ingress_egress_control {
            type filter hook forward priority filter; policy drop;
            # allow access to the vm itself in order to not break the normal functionality of Clover and SSH
            ip6 daddr 2001:db8:85a3:73f2:1c4a::2 ct state established,related,new counter accept
            ip6 saddr 2001:db8:85a3:73f2:1c4a::2 ct state established,related,new counter accept

            # not allow new connections from internet but allow new connections from inside
            ip6 daddr 2001:db8:85a3:73f2:1c4a::/79 ct state established,related counter accept
            ip6 saddr 2001:db8:85a3:73f2:1c4a::/79 ct state established,related,new counter accept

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
    end

    it "waits until the node is ready" do
      prog.node.vm.strand.update(label: "non-wait")
      expect { prog.bootstrap_rhizome }.to nap(5)
    end

    it "enables kubelet, grants control plane operator access, and buds a bootstrap rhizome process" do
      prog.node.vm.strand.update(label: "wait")
      operator_key = "ssh-ed25519 AAAAoperator operator@ubicloud"
      allow(Config).to receive(:operator_ssh_public_keys).and_return(operator_key)
      sshable = prog.vm.sshable
      second_login_key = SshKey.new(OpenSSL::PKey::EC.generate("secp384r1"))
      sshable.update(raw_private_key_2: second_login_key.keypair)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/nftables.conf > /dev/null", stdin: expected_nft_rules).ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now nftables").ordered
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n").ordered
      expect(sshable).to receive(:_cmd).with("sudo sysctl --system").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now kubelet").ordered
      authorized_keys = "#{sshable.keys.first.public_key}\n#{second_login_key.public_key}\n#{operator_key}\n"
      expect(sshable).to receive(:_cmd).with("tee /home/ubi/.ssh/authorized_keys > /dev/null", stdin: authorized_keys).ordered

      br_strand_ds = Strand.where(prog: "BootstrapRhizome")
      expect { prog.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
        .and change { br_strand_ds.count }.from(0).to(1)
      br_frame = br_strand_ds.get(:stack)[0]
      expect(br_frame["target_folder"]).to eq "kubernetes"
      expect(br_frame["subject_id"]).to eq prog.node.vm.id
      expect(br_frame["user"]).to eq "ubi"
      expect(br_frame).not_to have_key "no_bundler_install"
    end

    it "skips the bundler install when the node booted from a machine image" do
      prog.node.vm.strand.update(label: "wait")
      refresh_frame(prog, new_values: {"no_bundler_install" => true})
      sshable = prog.vm.sshable
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/nftables.conf > /dev/null", stdin: expected_nft_rules).ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now nftables").ordered
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n").ordered
      expect(sshable).to receive(:_cmd).with("sudo sysctl --system").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now kubelet").ordered

      expect { prog.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
      expect(Strand.where(prog: "BootstrapRhizome").get(:stack)[0]["no_bundler_install"]).to be true
    end

    it "does not grant operator access to control plane nodes when operator keys are not configured" do
      prog.node.vm.strand.update(label: "wait")
      sshable = prog.vm.sshable
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/nftables.conf > /dev/null", stdin: expected_nft_rules).ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now nftables").ordered
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n").ordered
      expect(sshable).to receive(:_cmd).with("sudo sysctl --system").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now kubelet").ordered

      expect { prog.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
    end

    it "does not grant operator access to worker nodes" do
      prog.node.vm.strand.update(label: "wait")
      refresh_frame(prog, new_values: {"nodepool_id" => kubernetes_nodepool.id})
      allow(Config).to receive(:operator_ssh_public_keys).and_return("ssh-ed25519 AAAAoperator operator@ubicloud")
      sshable = prog.vm.sshable
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/nftables.conf > /dev/null", stdin: expected_nft_rules).ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now nftables").ordered
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n").ordered
      expect(sshable).to receive(:_cmd).with("sudo sysctl --system").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now kubelet").ordered

      expect { prog.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
    end
  end

  describe "#wait_bootstrap_rhizome" do
    it "hops to assign_role if there are no sub-programs running" do
      st.update(prog: "Kubernetes::ProvisionKubernetesNode", label: "wait_bootstrap_rhizome", stack: [{}])
      expect { prog.wait_bootstrap_rhizome }.to hop("assign_role")
    end

    it "naps if there are sub-programs running" do
      st.update(prog: "Kubernetes::ProvisionKubernetesNode", label: "wait_bootstrap_rhizome", stack: [{}])
      Strand.create(parent_id: st.id, prog: "BootstrapRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { prog.wait_bootstrap_rhizome }.to nap(Strand::REAP_NAP)
    end
  end

  describe "#assign_role" do
    it "hops to init_cluster if this is the first node of the cluster" do
      node.destroy
      expect { prog.assign_role }.to hop("init_cluster")
    end

    it "hops to join_control_plane if this is the not the first node of the cluster" do
      expect { prog.assign_role }.to hop("join_control_plane")
    end

    it "hops to join_worker if a nodepool is specified to the prog" do
      refresh_frame(prog, new_values: {"nodepool_id" => kubernetes_nodepool.id})
      expect { prog.assign_role }.to hop("join_worker")
    end
  end

  describe "#init_cluster" do
    it "runs the init_cluster script if it's not started" do
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("NotStarted")
      # The service subnet cidr is randomly generated, so only the leading fields can be matched exactly.
      params = JSON.generate({
        node_name: "test-vm",
        cluster_name: "k8scluster",
        lb_hostname: kubernetes_cluster.endpoint,
        port: "443",
        private_subnet_cidr4: kubernetes_cluster.private_subnet.net4,
        private_subnet_cidr6: kubernetes_cluster.private_subnet.net6,
        node_ipv4: "172.19.145.65",
        node_ipv6: "2001:db8:85a3:73f2:1c4a::2",
      }).delete_suffix("}")
      expect(prog.vm.sshable).to receive(:d_run).with(
        "init_kubernetes_cluster", "/home/ubi/kubernetes/bin/init-cluster",
        stdin: /\A#{Regexp.escape(params)},"service_subnet_cidr6":"fd[0-9a-f:]+\/108"\}\z/, log: false,
      )

      expect { prog.init_cluster }.to nap(30)
    end

    it "naps if the init_cluster script is in progress" do
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("InProgress")
      expect { prog.init_cluster }.to nap(10)
    end

    it "pages and naps if the init_cluster script is failed" do
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("Failed")
      expect(prog.vm.sshable).to receive(:d_logs).with("init_kubernetes_cluster").and_return("error logs")
      expect { prog.init_cluster }.to nap(30)
      page = Page.from_tag_parts("KubernetesNodeInitClusterFailed", prog.node.ubid)
      expect(page.summary).to eq "init kubernetes cluster failed on node #{prog.node.ubid}"
      expect(page.resource_id).to eq prog.node.id
    end

    it "resolves any open page and hops if the init_cluster script is successful" do
      Prog::PageNexus.assemble("existing", ["KubernetesNodeInitClusterFailed", prog.node.ubid], prog.node.ubid, resource_id: prog.node.id)
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("Succeeded")
      expect { prog.init_cluster }.to hop("wait_api_server_lb")
      page = Page.from_tag_parts("KubernetesNodeInitClusterFailed", prog.node.ubid)
      expect(page.resolve_set?).to be true
    end

    it "hops if the init_cluster script is successful and no page exists" do
      expect(Page.from_tag_parts("KubernetesNodeInitClusterFailed", prog.node.ubid)).to be_nil
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("Succeeded")
      expect { prog.init_cluster }.to hop("wait_api_server_lb")
    end

    it "naps if the daemonizer check returns something unknown" do
      expect(prog.vm.sshable).to receive(:d_check).with("init_kubernetes_cluster").and_return("Unknown")
      expect { prog.init_cluster }.to nap(30)
    end
  end

  describe "#wait_api_server_lb" do
    let(:session) { Net::SSH::Connection::Session.allocate }

    before do
      allow(kubernetes_cluster.sshable).to receive(:connect).and_return(session)
    end

    it "hops once the api server answers through the load balancer" do
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get --raw=/healthz").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("ok", 0))
      expect { prog.wait_api_server_lb }.to hop("install_cni")
    end

    it "naps while the load balancer does not serve the api server yet" do
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get --raw=/healthz").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("couldn't get current server API group list: connection refused", 1))
      expect { prog.wait_api_server_lb }.to nap(5)
    end
  end

  describe "#join_control_plane" do
    it "runs the join_control_plane script if it's not started" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("NotStarted")

      cp_sshable = kubernetes_cluster.sshable
      expect(cp_sshable).to receive(:_cmd).with("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).and_return("jt\n")
      expect(cp_sshable).to receive(:_cmd).with("sudo kubeadm init phase upload-certs --upload-certs", log: false).and_return("something\ncertificate key:\nck")
      expect(cp_sshable).to receive(:_cmd).with("sudo kubeadm token create --print-join-command", log: false).and_return("discovery-token-ca-cert-hash dtcch")
      expect(prog.vm.sshable).to receive(:d_run).with(
        "join_control_plane", "kubernetes/bin/join-node",
        stdin: JSON.generate({
          is_control_plane: true,
          node_name: "test-vm",
          endpoint: "#{kubernetes_cluster.endpoint}:443",
          join_token: "jt",
          certificate_key: "ck",
          discovery_token_ca_cert_hash: "dtcch",
          node_ipv4: "172.19.145.65",
          node_ipv6: "2001:db8:85a3:73f2:1c4a::2",
        }),
        log: false,
      )

      expect { prog.join_control_plane }.to nap(15)
    end

    it "naps if the join_control_plane script is in progress" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("InProgress")
      expect { prog.join_control_plane }.to nap(10)
    end

    it "pages and naps if the join_control_plane script is failed" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("Failed")
      expect(prog.vm.sshable).to receive(:d_logs).with("join_control_plane").and_return("error logs")
      expect { prog.join_control_plane }.to nap(30)
      page = Page.from_tag_parts("KubernetesNodeJoinControlPlaneFailed", prog.node.ubid)
      expect(page.summary).to eq "join cp node to cluster failed on node #{prog.node.ubid}"
      expect(page.resource_id).to eq prog.node.id
    end

    it "resolves any open page and hops if the join_control_plane script is successful" do
      Prog::PageNexus.assemble("existing", ["KubernetesNodeJoinControlPlaneFailed", prog.node.ubid], prog.node.ubid, resource_id: prog.node.id)
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("Succeeded")
      expect { prog.join_control_plane }.to hop("install_cni")
      page = Page.from_tag_parts("KubernetesNodeJoinControlPlaneFailed", prog.node.ubid)
      expect(page.resolve_set?).to be true
    end

    it "hops if the join_control_plane script is successful and no page exists" do
      expect(Page.from_tag_parts("KubernetesNodeJoinControlPlaneFailed", prog.node.ubid)).to be_nil
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("Succeeded")
      expect { prog.join_control_plane }.to hop("install_cni")
    end

    it "naps if the daemonizer check returns something unknown" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_control_plane").and_return("Unknown")
      expect { prog.join_control_plane }.to nap(30)
    end
  end

  describe "#join_worker" do
    before { refresh_frame(prog, new_values: {"nodepool_id" => kubernetes_nodepool.id}) }

    it "runs the join-worker-node script if it's not started" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("NotStarted")

      cp_sshable = kubernetes_cluster.sshable
      expect(cp_sshable).to receive(:_cmd).with("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).and_return("\njt\n")
      expect(cp_sshable).to receive(:_cmd).with("sudo kubeadm token create --print-join-command", log: false).and_return("discovery-token-ca-cert-hash dtcch")
      expect(prog.vm.sshable).to receive(:d_run).with(
        "join_worker", "kubernetes/bin/join-node",
        stdin: JSON.generate({
          is_control_plane: false,
          node_name: "test-vm",
          endpoint: "#{kubernetes_cluster.endpoint}:443",
          join_token: "jt",
          discovery_token_ca_cert_hash: "dtcch",
          node_ipv4: "172.19.145.65",
          node_ipv6: "2001:db8:85a3:73f2:1c4a::2",
          node_labels: {"ubicloud.com/nodepool" => kubernetes_nodepool.ubid},
        }),
        log: false,
      )

      expect { prog.join_worker }.to nap(15)
    end

    it "naps if the join-worker-node script is in progress" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("InProgress")
      expect { prog.join_worker }.to nap(10)
    end

    it "pages and naps if the join-worker-node script is failed" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("Failed")
      expect(prog.vm.sshable).to receive(:d_logs).with("join_worker").and_return("error logs")
      expect { prog.join_worker }.to nap(30)
      page = Page.from_tag_parts("KubernetesNodeJoinWorkerFailed", prog.node.ubid)
      expect(page.summary).to eq "join worker node to cluster failed on node #{prog.node.ubid}"
      expect(page.resource_id).to eq prog.node.id
    end

    it "resolves any open page and hops if the join-worker-node script is successful" do
      Prog::PageNexus.assemble("existing", ["KubernetesNodeJoinWorkerFailed", prog.node.ubid], prog.node.ubid, resource_id: prog.node.id)
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("Succeeded")
      expect { prog.join_worker }.to hop("install_cni")
      page = Page.from_tag_parts("KubernetesNodeJoinWorkerFailed", prog.node.ubid)
      expect(page.resolve_set?).to be true
    end

    it "hops if the join-worker-node script is successful and no page exists" do
      expect(Page.from_tag_parts("KubernetesNodeJoinWorkerFailed", prog.node.ubid)).to be_nil
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("Succeeded")
      expect { prog.join_worker }.to hop("install_cni")
    end

    it "naps if the daemonizer check returns something unknown" do
      expect(prog.vm.sshable).to receive(:d_check).with("join_worker").and_return("Unknown")
      expect { prog.join_worker }.to nap(30)
    end
  end

  describe "#install_cni" do
    it "chains portmap after ubicni and configures it with the VM's ephemeral prefix" do
      expected_config = <<~CONFIG
        {
          "cniVersion": "1.0.0",
          "name": "ubicni-network",
          "plugins": [
            {
              "type": "ubicni",
              "ranges":{
                  "subnet_ipv6": "2001:db8:85a3:73f2:1c4a::/80",
                  "subnet_ula_ipv6": "fd40:1a0a:8d48:182a::/79",
                  "subnet_ipv4": "172.19.145.64/26"
              }
            },
            {
              "type": "portmap",
              "capabilities": {"portMappings": true}
            }
          ]
        }
      CONFIG
      expect(prog.vm.sshable).to receive(:_cmd).with("sudo tee /etc/cni/net.d/ubicni-config.conflist", stdin: expected_config)
      expect { prog.install_cni }.to hop("approve_new_csr")
    end

    it "uses the VM's actual ephemeral prefix on hosts with narrow delegations" do
      prog.vm.update(ephemeral_net6: "2607:f5b7:9:1a:0:355c::/95")
      expected_config = <<~CONFIG
        {
          "cniVersion": "1.0.0",
          "name": "ubicni-network",
          "plugins": [
            {
              "type": "ubicni",
              "ranges":{
                  "subnet_ipv6": "2607:f5b7:9:1a:0:355c:0:0/96",
                  "subnet_ula_ipv6": "fd40:1a0a:8d48:182a::/79",
                  "subnet_ipv4": "172.19.145.64/26"
              }
            },
            {
              "type": "portmap",
              "capabilities": {"portMappings": true}
            }
          ]
        }
      CONFIG
      expect(prog.vm.sshable).to receive(:_cmd).with("sudo tee /etc/cni/net.d/ubicni-config.conflist", stdin: expected_config)
      expect { prog.install_cni }.to hop("approve_new_csr")
    end
  end

  describe "#approve_new_csr" do
    let(:session) { Net::SSH::Connection::Session.allocate }

    before do
      allow(kubernetes_cluster.sshable).to receive(:connect).and_return(session)
    end

    it "naps if no pending or approved csr exists yet" do
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Approved/' && /kubelet-serving/ && /'test-vm'/ {print $1}' | tail -1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("\n", 0))
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Pending/' && /kubelet-serving/ && /'test-vm'/ {print $1}' | tail -1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("\n", 0))
      expect { prog.approve_new_csr }.to nap(5)
    end

    it "skips approve if the csr is already approved" do
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Approved/' && /kubelet-serving/ && /'test-vm'/ {print $1}' | tail -1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("csr-abc123\n", 0))
      expect { prog.approve_new_csr }.to exit({node_id: prog.node.id})
      expect(kubernetes_cluster.sync_internal_dns_config_set?(cached: false)).to be true
      expect(kubernetes_cluster.sync_worker_mesh_set?(cached: false)).to be true
      expect(kubernetes_cluster.update_billing_records_set?(cached: false)).to be true
    end

    it "approves the csr when it is pending" do
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Approved/' && /kubelet-serving/ && /'test-vm'/ {print $1}' | tail -1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("\n", 0))
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Pending/' && /kubelet-serving/ && /'test-vm'/ {print $1}' | tail -1").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("csr-abc123\n", 0))
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s certificate approve csr-abc123").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("approved", 0))
      expect { prog.approve_new_csr }.to exit({node_id: prog.node.id})
      expect(kubernetes_cluster.sync_internal_dns_config_set?(cached: false)).to be true
      expect(kubernetes_cluster.sync_worker_mesh_set?(cached: false)).to be true
      expect(kubernetes_cluster.update_billing_records_set?(cached: false)).to be true
    end
  end

  describe "#destroy" do
    it "resolves the node provisioning pages and exits" do
      %w[KubernetesNodeInitClusterFailed KubernetesNodeJoinControlPlaneFailed KubernetesNodeJoinWorkerFailed].each do
        Prog::PageNexus.assemble("existing", [it, node.ubid], node.ubid, resource_id: node.id)
      end

      expect { prog.destroy }.to exit({"msg" => "provisioning canceled"})

      %w[KubernetesNodeInitClusterFailed KubernetesNodeJoinControlPlaneFailed KubernetesNodeJoinWorkerFailed].each do
        expect(Page.from_tag_parts(it, node.ubid).resolve_set?).to be true
      end
    end

    it "exits when no node provisioning page is open" do
      expect { prog.destroy }.to exit({"msg" => "provisioning canceled"})
    end

    it "exits when the node was never created" do
      refresh_frame(prog, new_values: {"node_id" => nil})
      expect { prog.destroy }.to exit({"msg" => "provisioning canceled"})
    end
  end
end

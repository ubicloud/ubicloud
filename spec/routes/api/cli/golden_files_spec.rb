# frozen_string_literal: true

require_relative "spec_helper"
require "open3"

RSpec.describe Clover, "cli" do
  let(:now) { Time.utc(2025, 11, 21, 15, 22, 32) }

  before { allow(Time).to receive(:now).and_return(now) }

  it "produces expected output for commands" do
    golden_file_dir = "spec/routes/api/cli/golden-files"
    output_dir = "spec/routes/api/cli/spec-output-files"
    diff_file = "cli-golden-files.diff"
    Dir.mkdir(output_dir) unless File.directory?(output_dir)

    postgres_project = Project.create(name: "postgres")
    expect(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id).at_least(:once)
    expect(Config).to receive(:kubernetes_service_project_id).and_return(postgres_project.id).at_least(:once)
    expect(Config).to receive(:github_app_name).and_return("test-app").at_least(:once)
    expect(Vm).to receive(:generate_ubid).and_return(UBID.parse("vmdzyppz6j166jh5e9t2dwrfas"), UBID.parse("vmc9b4yf8r424nna257b3ck3j3"))
    expect(PrivateSubnet).to receive(:generate_ubid).and_return(UBID.parse("psfzm9e26xky5m9ggetw4dpqe2"))
    expect(Nic).to receive(:generate_ubid).and_return(UBID.parse("nc69z0cda8jt0g5b120hamn4vf"), UBID.parse("nchfcq5bmsae7mc7bm6nx82d2n"))
    expect(Firewall).to receive(:generate_uuid).and_return("24242d92-217b-85fc-b891-7046af3c1150", "f6965763-2e93-8dfc-83fa-abe25e328716")
    expect(FirewallRule).to receive(:generate_uuid).and_return("51e5bc7d-245b-8df8-bf91-7c5d150cb160", "3b367895-7f18-89f8-a295-ff247e9d5192", "74d389ba-5d08-85f8-9b78-7bcd36e59380", "87bb24eb-ec67-81f8-9b79-be823efc6b55", "305d838d-a3cd-85f8-aa08-9a66e71a5877", "5aa5b086-37bd-81f8-8d03-dd4b0e09a436", "20c360fa-bc06-8df8-b067-33f4a1ebdbbd", "2b628450-25bd-8df8-8b42-fb5cc5d01ad1", "da42e2ef-b5f1-8df8-966d-1387afb1b2f4", "bc9b093a-0e00-89f8-991a-5e0cd15a7942", "b5e13849-a04f-89f8-b564-ab8ad37298aa", "e46b8b76-88e2-89f8-972b-692232699d16", "e0804078-98cf-85f8-bf74-702ec92c91e8", "b9af944c-6d1f-85f8-952e-534b2c02130f", "0f82609b-d03f-81f8-92f7-b19258f6b9cc", "d62c8465-7f9b-85f8-a548-5a8772352988", "ff48a299-529c-8df8-993a-ddb0450be4a4", "ce327a30-12cb-8df8-86c3-d2db53a4b837", "9c2a0f20-850d-8df8-a67f-46dc6fda3935", "5d4ba3b9-6001-81f8-83a6-6f954b0417f6")
    expect(PostgresResource).to receive(:generate_uuid).and_return("dd0375a6-1c66-82d0-a5e8-af1e8527a8a2")
    expect(PostgresMetricDestination).to receive(:generate_uuid).and_return("45754ea1-c139-8a8d-af18-7b24e0dbc7de")
    SshPublicKey.create_with_id("32092997-2a00-8f33-8129-4c0f18e5153c", project_id: @project.id, name: "spk", public_key: "a a")
    cli(%w[vm eu-central-h1/test-vm create] << "ssh-rsa a")
    @vm = Vm.first
    @vm.update(display_state: "running")
    add_ipv4_to_vm(@vm, "128.0.0.1")
    @vm.user_nic.update(private_ipv4: "10.67.141.133/32", private_ipv6: "fda0:d79a:93e7:d4fd:1c2::0/80")
    Invoice.create_with_id("e3d2c4b6-5a7b-803b-9cad-2e3f4a5b6c7d", project_id: @project.id, invoice_number: "2510-4ddfa430e8-0001", status: "unpaid", begin_time: Time.utc(2025, 10), end_time: Time.utc(2025, 11), created_at: Time.utc(2025, 11), content: {
      "subtotal" => 10.0,
      "discount" => 1.0,
      "credit" => 0.5,
      "cost" => 8.5,
      "resources" => [{
        "resource_id" => @vm.id,
        "resource_name" => "test-vm",
        "line_items" => [{
          "location" => "eu-central-h1",
          "resource_type" => "VmVCpu",
          "resource_family" => "standard",
          "description" => "standard-2 Virtual Machine",
          "amount" => 2.0,
          "duration" => 44640,
          "cost" => 10.0,
        }],
      }],
    })
    UsageAlert.create_with_id("c1f0a2b4-3d5e-836a-9a7b-0c1d2e3f4a5b", project_id: @project.id, user_id: @account.id, name: "test-alert", limit: 100)
    UsageAlert.create_with_id("d2e1b3c5-4f6a-836a-8b9c-1d2e3f4a5b6c", project_id: @project.id, user_id: @account.id, name: "-", limit: 1000, cutoff: true)
    @ps = PrivateSubnet.first
    @ps.update(net4: "172.27.99.128/26", net6: "fdd9:1ea7:125d:5fa4::/64")
    Prog::Vm::Nexus.assemble("some_ssh key", postgres_project.id, private_subnet_id: @ps.id, allow_private_subnet_in_other_project: true)

    gi = GithubInstallation.create_with_id("6e3ae4a8-5474-8a01-b485-3b02ac649c5f", project_id: @project.id, installation_id: 12345678, name: "test-installation-name", type: "user")
    gp = GithubRepository.create_with_id("a58006b6-0879-8616-936a-62234e244f2f", installation_id: gi.id, name: "test-installation-name/test-repository-name")
    GithubCacheEntry.create_with_id("967f7e02-68f8-8a0e-9917-fd13d5f33501", repository_id: gp.id, key: "test-key", version: "test-version", scope: "test-scope", size: 10987654321, created_by: gp.id, created_at: now, last_accessed_at: now, committed_at: now)

    expect(Config).to receive(:postgres_service_hostname_v3).and_return("pg.example.com").at_least(:once)
    expect(Vm).to receive(:generate_ubid).and_return(UBID.parse("vma9rnygexga6jns6x3yj9a6b2"))
    DnsZone.create(project_id: postgres_project.id, name: "pg.example.com")
    expect(PrivateSubnet).to receive(:generate_ubid).and_return(UBID.parse("psnqtahcasrj1hn16kh1ygekmn"))
    expect(Firewall).to receive(:generate_uuid).and_return("30a3eec9-afb5-81fc-bbb5-8691d252ef03")
    expect(Nic).to receive(:generate_ubid).and_return(UBID.parse("nc2kyevjaqey6h0et8qj89zvm1"))

    cli(%w[pg eu-central-h1/test-pg create -s standard-2 -S 64 -t foo=bar -v 16])
    pg = PostgresResource.first(name: "test-pg")
    pg.pg_firewall_rules.find { it.ubid == "frpqgkgjd09y4pnjaq2pkeacam" }.update(description: "pg-fw-desc")
    pg.update(user_config: {allow_in_place_tablespaces: "on", max_connections: "1000"}, pgbouncer_user_config: {server_round_robin: "1", disable_pqexec: "1"})
    backup = Struct.new(:key, :last_modified)
    expect(MinioCluster).to receive(:first).and_return(instance_double(MinioCluster, url: "dummy-url", root_certs: "dummy-certs")).at_least(:once)
    expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", now - 5 * 60 * 60)])).at_least(:once)

    cli(%w[pg eu-central-h1/test-pg reset-superuser-password bar456FOO123])
    cli(%w[pg eu-central-h1/test-pg add-metric-destination foo bar https://baz.example.com])
    PrivateSubnet.first(name: "#{pg.ubid}-subnet").update(net4: "10.147.205.0/26", net6: "fdab:de77:9a94:fa70::/64")

    expect(Firewall).to receive(:generate_uuid).and_return("e9843761-3af7-85fc-ba6a-1709852cf736")
    expect(PrivateSubnet).to receive(:generate_ubid).and_return(UBID.parse("pshfgpzvs0t20gpezmz2kkk8e4"))
    cli(%w[ps eu-central-h1/test-ps create])
    PrivateSubnet["pshfgpzvs0t20gpezmz2kkk8e4"].update(net4: "10.147.204.0/26", net6: "fdab:de77:9a94:fa69::/64")

    expect(LoadBalancer).to receive(:generate_uuid).and_return("dd91e986-6ac4-882b-ac39-1d430f899d96")
    lb = Prog::Vnet::LoadBalancerNexus.assemble(@ps.id, name: "test-lb", src_port: 12345, dst_port: 54321).subject
    lb.add_vm(@vm)

    expect(KubernetesCluster).to receive(:generate_ubid).and_return(UBID.parse("kcnzrctjjg4j4g6eqvdsvzthwp"))
    expect(KubernetesNodepool).to receive(:generate_uuid).and_return("2432784b-3c9e-8a75-900d-df23880643ec", "0a93e588-f81d-8e75-bc3a-4c5a96c319cc", "59c8ad4f-7150-8a75-a431-d2e0978ab018")
    expect(Firewall).to receive(:generate_uuid).and_return("850f5687-1a76-8dfc-8949-a115826d20e7", "f26fd163-5a81-8dfc-a7f7-0802917b40c2", "0ec68714-d66c-81fc-ab4d-33235e8daea3")
    expect(FirewallRule).to receive(:generate_uuid).and_return("d5889073-4aed-89f8-8894-1c376ebea8f6", "0803b040-d565-81f8-b2ed-f4d28df19f7c", "753678ce-8c3c-8dfc-83ce-00abd4f0f3fe", "45b6f212-bedb-8dfc-b8f2-0bcbe963d5bb", "04dd799d-ef69-8dfc-b58a-1bef3dd69f86", "0acdc686-2462-85fc-9adb-cbd713cb33dd", "b62d8f1b-2c71-89fc-a087-fa4193dcd90b", "4fed0d91-99a9-8dfc-b392-36ad164bd580", "17bd4390-d26e-85fc-a2df-b22a6a0bb697", "32e35994-9dde-89fc-861a-44582c6528be", "ab1ceb1f-faec-81fc-8b4f-a17d15e17da0", "ffbcca2e-550e-81fc-a60d-b39e665c6aeb")
    expect(PrivateSubnet).to receive(:generate_ubid).and_return(UBID.parse("ps788q81w5w26h900k13ad8bkx"))
    cli(%W[kc eu-central-h1/test-kc create -c 1 -z standard-2 -w 1 -v #{Option.selectable_kubernetes_versions[1]}])

    expect(Vm).to receive(:generate_ubid).and_return(UBID.parse("vmgbbazmznfa0mp49nzh5v0z25"), UBID.parse("vmnwfmjk5k462kkzsfa4n1h4xm"), UBID.parse("vm83agwbp1j60jwakbbmsxmzbe"))
    expect(Nic).to receive(:generate_ubid).and_return(UBID.parse("ncnqx1bbxgra7k8r9k9qwvspwd"), UBID.parse("nc1c3bggqpxt5kqqrdtkym1g03"), UBID.parse("ncasemdftr1y2pqrp2qx240tjq"))
    kubernetes_cluster = KubernetesCluster.first
    vms = ["kc-cp-vm", "kc-np-vm", "kc-np-vm-2"].map do |vm_name|
      Prog::Vm::Nexus.assemble_with_sshable(
        Config.kubernetes_service_project_id,
        sshable_unix_user: "ubi",
        name: vm_name,
        location_id: kubernetes_cluster.location.id,
        size: kubernetes_cluster.target_node_size,
        storage_volumes: [{encrypted: true, size_gib: kubernetes_cluster.target_node_storage_size_gib}],
        boot_image: "kubernetes-#{kubernetes_cluster.version.tr(".", "_")}",
        private_subnet_id: kubernetes_cluster.private_subnet_id,
        allow_private_subnet_in_other_project: true,
        enable_ip4: true,
      ).subject
    end
    PrivateSubnet.first(name: "#{kubernetes_cluster.ubid}-subnet").update(net4: "10.147.206.0/26", net6: "fdab:de77:9a94:fa71::/64", nic_ipv4_prefix_len: 32)
    vms[0].update(ephemeral_net6: "ccab:de77:9a94:fa69::/64")
    vms[1].update(ephemeral_net6: "bbab:de77:9a94:fa69::/64")
    vms[2].update(ephemeral_net6: "abab:de77:9a94:fa69::/64")
    add_ipv4_to_vm(vms[0], "129.0.0.2")
    add_ipv4_to_vm(vms[1], "130.0.0.3")
    add_ipv4_to_vm(vms[2], "131.0.0.4")
    KubernetesNode.create(vm_id: vms[0].id, kubernetes_cluster_id: kubernetes_cluster.id)
    KubernetesNode.create(vm_id: vms[1].id, kubernetes_cluster_id: kubernetes_cluster.id, kubernetes_nodepool_id: KubernetesNodepool.first.id)
    KubernetesNode.create(vm_id: vms[2].id, kubernetes_cluster_id: kubernetes_cluster.id, kubernetes_nodepool_id: KubernetesNodepool.first.id)
    KubernetesNodepool.first.update(node_count: 2, version: Option.kubernetes_versions[2])
    kubernetes_cluster.update(kubeconfig: "example-kubeconfig")
    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "test-kc-np2", node_count: 1, kubernetes_cluster_id: kubernetes_cluster.id)
    kubernetes_cluster.strand.update(label: "wait")
    Strand.where(id: KubernetesNodepool.select(:id)).update(label: "wait")

    ie_lb = LoadBalancer.create_with_id("5294a529-4a52-942b-5294-a5294a5294a5", private_subnet_id: @ps.id, name: "ie-lb", health_check_endpoint: "/up", project_id: postgres_project.id, hostname_version: 2)
    InferenceEndpoint.create(
      name: "test-model", model_name: "test-model", project_id: postgres_project.id,
      is_public: true, visible: true, load_balancer_id: ie_lb.id,
      location_id: Location::LEASEWEB_WDC02_ID, vm_size: "standard-2",
      replica_count: 1, boot_image: "image", storage_volumes: [],
      engine_params: "", engine: "vllm", private_subnet_id: @ps.id,
      tags: {"capability" => "Text Generation", "display_name" => "Test Model", "hf_model" => "test-org/test-model"},
    )
    ir = InferenceRouter.create(
      name: "ir-name", location_id: Location::LEASEWEB_WDC02_ID, vm_size: "standard-2",
      replica_count: 1, project_id: postgres_project.id, load_balancer_id: ie_lb.id, private_subnet_id: @ps.id,
    )
    irm = InferenceRouterModel.create(
      model_name: "Qwen/Qwen3-VL-235B-Instruct",
      prompt_billing_resource: "qwen-3-vl-235b-input",
      completion_billing_resource: "qwen-3-vl-235b-output",
      project_inflight_limit: 100, project_prompt_tps_limit: 10_000,
      project_completion_tps_limit: 10_000, visible: true,
      tags: {"capability" => "Text Generation", "hf_model" => "Qwen/Qwen3-VL-235B-Instruct", "multimodal" => true, "context_length" => "64k"},
    )
    InferenceRouterTarget.create(
      name: "test-target", host: "test-host", api_key: "test-key",
      inflight_limit: 10, priority: 1,
      inference_router_model_id: irm.id, inference_router_id: ir.id, enabled: true,
    )

    expect(Vm).to receive(:generate_ubid).and_return(UBID.parse("vmz7b0dxt40t4g7rnmag9hct7c")).at_least(:once)
    expect(PrivateSubnet).to receive(:generate_ubid).and_return(UBID.parse("ps9a8v5tm1020qn73f0c7db0x7")).at_least(:once)
    fw_uuids = %w[2b4ae5cf-1aac-8dfc-bc80-c87e3e381e10 f5e6cb31-e580-81fc-88d6-a379f13494bf].cycle
    expect(Firewall).to receive(:generate_uuid).and_invoke(-> { fw_uuids.next }).at_least(:once)
    fwr_uuids = %w[c81cb3d1-81bc-89f8-96c8-6b4e8d4375bd e3fdf2f2-2603-85f8-b0f9-3fc2c28636cd 99785615-0cc7-8df8-a937-4f1d26b620c8 168054f0-e069-89f8-b12a-e4b010cf47b5 6d590d38-5f88-89f8-b6d8-0a079e1c61b6 9ccb12b4-813c-81f8-9ffc-4a2da3236e51 c5146202-2682-85f8-985f-91adfa07c3da ab7066fa-399b-8df8-a650-826d095211af 3d0c8e62-ad6f-85f8-b9f0-17f02a007d34 7a494601-25ec-85f8-8cb9-b84e05894d2e a4161d96-595a-85f8-a95b-5893bd5b34b1 2d1e405e-6e6f-81f8-8d10-0d9ed6496fcb 2f0b82a9-fac2-85f8-8991-d29b3893633b].cycle
    expect(FirewallRule).to receive(:generate_uuid).and_invoke(-> { fwr_uuids.next }).at_least(:once)
    expect(PostgresResource).to receive(:generate_uuid).and_return("97eb0a77-7869-86d0-9dcb-a46416ddc5c9").at_least(:once)
    expect(PostgresMetricDestination).to receive(:generate_uuid).and_return("46d93419-abcc-8a8d-823a-55efe660727f").at_least(:once)
    expect(Nic).to receive(:generate_ubid).and_return(UBID.parse("nc186qw3d23j1kzsgjqg2t811r")).at_least(:once)
    expect(LoadBalancer).to receive(:generate_uuid).and_return("eb8e0b21-94f2-8c2b-82c8-da57fcfe88c7").at_least(:once)
    ApiKey.create_with_id("13012223-089c-8953-ac55-889bca83c6e5", owner_table: "project", owner_id: @project.id, used_for: "inference_endpoint", project_id: @project.id, key: "89k2Q8FSzNU3lbQ1ZIpS6HCAQzxplOq1")
    expect(ApiKey).to receive(:random_key).and_return("B5T6fbB5wXBX9kZEEdQXmAWbNY9rWuoL").at_least(:once)
    expect(ApiKey).to receive(:generate_uuid).and_return("6677de33-3888-8953-bde1-ed8a8137d507").at_least(:once)
    expect(SshPublicKey).to receive(:generate_uuid).and_return("7c2410cd-511a-8b33-8771-8a169d368d2d").at_least(:once)

    cli_commands = []
    cli_commands.concat File.readlines("spec/routes/api/cli/golden-file-commands/success.txt").map { [it, {}] }
    cli_commands.concat File.readlines("spec/routes/api/cli/golden-file-commands/error.txt").map { [it, {status: 400}] }
    cli_commands.concat File.readlines("spec/routes/api/cli/golden-file-commands/missing.txt").map { [it, {status: 404}] }
    cli_commands.concat File.readlines("spec/routes/api/cli/golden-file-commands/confirm.txt").map { [it, {confirm_prompt: "Confirmation"}] }
    Dir["spec/routes/api/cli/golden-file-commands/execute/*.txt"].each do |f|
      cmd = File.basename(f).delete_suffix(".txt")
      cli_commands.concat File.readlines(f).map { [it, {command_execute: cmd, ubi_version: "1.1.0"}] }
    end

    cli_commands_hash = {}
    cli_commands.each do |cmd, kws|
      cmd.chomp!
      lowercase_cmd = cmd.downcase
      if (other_cmd = cli_commands_hash[lowercase_cmd])
        raise "Golden file commands differ only in case and would break on case insensitive file systems:\n#{cmd}\n#{other_cmd}"
      end

      cli_commands_hash[lowercase_cmd] = cmd
      body = DB.transaction(savepoint: true, rollback: :always) do
        args = cmd.shellsplit
        allow(Config).to receive(:stripe_secret_key).and_return((args.first == "bi") ? "secret_key" : nil)
        cli(args, ubi_version: args.include?("help") ? "1.1.0" : "1.0.0", **kws)
      end
      File.write(File.join(output_dir, "#{cmd.tr("/", "_")}.txt"), body)
    end

    diff, = Open3.capture2e("diff", "-u", golden_file_dir, output_dir)
    output_matches_golden_files = diff.empty?

    if diff.empty?
      File.delete(diff_file) if File.file?(diff_file)
    else
      File.write(diff_file, diff)
    end

    expect(output_matches_golden_files).to be_truthy, "differences are in #{diff_file}"

    # Only clear output directory on success
    Dir["#{output_dir}/*.txt"].each do |f|
      File.delete(f)
    end
    File.delete(File.join(output_dir, ".txt"))
    Dir.rmdir(output_dir)
  end
end

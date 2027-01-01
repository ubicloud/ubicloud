# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Test::GithubRunner do
  def sawyer_resource(data)
    Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"), data)
  end

  subject(:gr_test) {
    described_class.new(described_class.assemble([{"name" => "github_runner_ubuntu_2204"}]))
  }

  let(:client) { instance_double(Octokit::Client) }

  before do
    allow(Config).to receive_messages(github_runner_service_project_id: "fabd95f8-d002-8ed2-9f4c-00625eb7f574", vm_pool_project_id: "c3fd495f-9888-82d2-8100-7fae94e87e27")
    expect(Config).to receive(:e2e_github_installation_id).and_return(123456).at_least(:once)
    allow(Github).to receive(:installation_client).with(Config.e2e_github_installation_id, auto_paginate: true).and_return(client)
  end

  describe ".assemble" do
    it "assemble with aws provider" do
      location_id = "5f0db214-de30-8420-8a11-98014b01c5b5"
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location_id)
      expect(Config).to receive(:e2e_aws_assume_role).and_return(nil)
      expect(Config).to receive(:e2e_aws_access_key).and_return("access_key")
      expect(Config).to receive(:e2e_aws_secret_key).and_return("secret_key")
      expect(Config).to receive(:e2e_cache_proxy_download_url).and_return("http://example.com/cache-proxy")
      expect(Config).to receive(:e2e_cache_proxy_arm64_download_url).and_return("http://example.com/cache-proxy-arm64")
      described_class.assemble([], provider: "aws")
      expect(Location[location_id]).not_to be_nil
      expect(LocationCredentialAws[location_id].access_key).to eq("access_key")
      project = GithubInstallation.first.project
      expect(project.get_ff_cache_proxy_download_url).to eq({"x64" => "http://example.com/cache-proxy", "arm64" => "http://example.com/cache-proxy-arm64"})
      expect(project.billing_info.stripe_id).to eq "0"
    end

    it "assemble with aws provider using assume_role" do
      location_id = "5f0db214-de30-8420-8a11-98014b01c5b5"
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location_id)
      expect(Config).to receive(:e2e_aws_assume_role).and_return("arn:aws:iam::123:role/e2e").at_least(:once)
      expect(Config).to receive(:e2e_aws_access_key).and_return(nil)
      expect(Config).to receive(:e2e_aws_secret_key).and_return(nil)
      expect(Config).to receive(:e2e_cache_proxy_download_url).and_return("")
      described_class.assemble([], provider: "aws")
      expect(LocationCredentialAws[location_id].assume_role).to eq("arn:aws:iam::123:role/e2e")
      expect(LocationCredentialAws[location_id].access_key).to be_nil
    end

    it "sets only the arm64 cache proxy url when only it is given" do
      expect(Config).to receive(:e2e_cache_proxy_download_url).and_return("")
      expect(Config).to receive(:e2e_cache_proxy_arm64_download_url).and_return("http://example.com/cache-proxy-arm64")
      described_class.assemble([])
      expect(GithubInstallation.first.project.get_ff_cache_proxy_download_url).to eq({"arm64" => "http://example.com/cache-proxy-arm64"})
    end

    it "assembles with gcp provider, sending every runner to GCP" do
      gcp_location_id = Location.generate_uuid
      subnet_id = PrivateSubnet.generate_uuid
      expect(Config).to receive_messages(github_runner_gcp_location_id: gcp_location_id, github_runner_gcp_private_subnet_id: subnet_id, e2e_cache_proxy_download_url: "")
      expect(Config).to receive(:e2e_gcp_credentials_base64_json).and_return(Base64.encode64({project_id: "e2e-gcp", client_email: "e2e@e2e-gcp.iam.gserviceaccount.com"}.to_json))
      strand = described_class.assemble([{"name" => "github_runner_ubuntu_2204"}, {"name" => "github_runner_ubuntu_2404"}], provider: "gcp")
      expect(strand.stack.first["labels"]).to eq(["ubicloud-premium-8-ubuntu-2204", "ubicloud-premium-8-ubuntu-2404"])
      expect(strand.stack.first["gcp_runner_labels"]).to eq([])
      project = GithubInstallation.first.project
      expect(project.get_ff_aws_alien_runners_ratio).to eq(1)
      expect(project.get_ff_gcp_alien_runners_ratio).to eq(1)
      expect(LocationCredentialGcp[gcp_location_id].project_id).to eq("e2e-gcp")
      subnet = PrivateSubnet[subnet_id]
      expect(subnet.name).to eq(PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME)
      expect(subnet.location_id).to eq(gcp_location_id)
      expect(subnet.net4.netmask.prefix_len).to eq(16)
    end

    it "assembles labels based on test case names" do
      strand = described_class.assemble([{"name" => "github_runner_ubuntu_2204"}, {"name" => "github_runner_ubuntu_2404"}])
      expect(strand.stack.first["labels"]).to eq(["ubicloud-standard-2-ubuntu-2204", "ubicloud-standard-2-ubuntu-2404"])
    end

    it "keeps metal runners off alien clouds" do
      described_class.assemble([{"name" => "github_runner_ubuntu_2204"}])
      expect(GithubInstallation.first.project.get_ff_no_alien_runners).to be(true)
    end

    it "stores boot images and vm host id to download on the metal host" do
      strand = described_class.assemble([
        {"name" => "github_runner_ubuntu_2204", "images" => ["github-ubuntu-2204"]},
        {"name" => "github_runner_ubuntu_2404", "images" => ["github-ubuntu-2404"]},
      ], vm_host_id: "f3b2d3e0-0000-0000-0000-000000000000")
      expect(strand.stack.first["boot_images"]).to eq(["github-ubuntu-2204", "github-ubuntu-2404"])
      expect(strand.stack.first["vm_host_id"]).to eq("f3b2d3e0-0000-0000-0000-000000000000")
    end

    it "does not store boot images when no vm host id is given" do
      strand = described_class.assemble([{"name" => "github_runner_ubuntu_2204", "images" => ["github-ubuntu-2204"]}])
      expect(strand.stack.first["boot_images"]).to eq([])
    end

    it "includes arm64 labels for aws provider" do
      location_id = "5f0db214-de30-8420-8a11-98014b01c5b5"
      expect(Config).to receive(:github_runner_aws_location_id).and_return(location_id)
      expect(Config).to receive(:e2e_aws_assume_role).and_return(nil)
      expect(Config).to receive(:e2e_aws_access_key).and_return("access_key")
      expect(Config).to receive(:e2e_aws_secret_key).and_return("secret_key")
      expect(Config).to receive(:e2e_cache_proxy_download_url).and_return("")
      strand = described_class.assemble([{"name" => "github_runner_ubuntu_2204"}, {"name" => "github_runner_ubuntu_2404"}, {"name" => "github_runner_ubuntu_2604"}], provider: "aws")
      expect(strand.stack.first["labels"]).to eq([
        "ubicloud-standard-2-ubuntu-2204", "ubicloud-standard-2-ubuntu-2404", "ubicloud-standard-2-ubuntu-2604",
        "ubicloud-standard-2-arm-ubuntu-2204", "ubicloud-standard-2-arm-ubuntu-2404", "ubicloud-standard-2-arm-ubuntu-2604",
      ])
    end
  end

  describe "#start" do
    it "hops to trigger_test_run when provider is aws" do
      expect(gr_test).to receive(:frame).and_return({"provider" => "aws"})
      expect { gr_test.start }.to hop("trigger_test_run")
    end

    it "hops to trigger_test_run when provider is gcp" do
      refresh_frame(gr_test, new_values: {"provider" => "gcp"})
      expect { gr_test.start }.to hop("trigger_test_run")
    end

    it "hops to wait_image_downloads without downloading when there are no images" do
      expect { gr_test.start }.to hop("wait_image_downloads")
      expect(Strand.where(prog: "DownloadBootImage")).to be_empty
    end

    it "triggers the runner image downloads and hops to wait_image_downloads" do
      vm_host = create_vm_host
      refresh_frame(gr_test, new_values: {"vm_host_id" => vm_host.id, "boot_images" => ["github-ubuntu-2204"]})
      expect { gr_test.start }.to hop("wait_image_downloads")
      expect(Strand.where(prog: "DownloadBootImage").count).to eq(1)
    end
  end

  describe "#wait_image_downloads" do
    let(:vm_host) { create_vm_host }

    it "hops to create_vm_pool when there are no images to wait for" do
      refresh_frame(gr_test, new_values: {"vm_host_id" => vm_host.id, "boot_images" => []})
      expect { gr_test.wait_image_downloads }.to hop("create_vm_pool")
    end

    context "with runner images on the metal host" do
      before do
        refresh_frame(gr_test, new_values: {"vm_host_id" => vm_host.id, "boot_images" => ["github-ubuntu-2204"]})
      end

      it "naps until the image is activated" do
        BootImage.create(vm_host_id: vm_host.id, name: "github-ubuntu-2204", version: "1", activated_at: nil, size_gib: 0)
        expect { gr_test.wait_image_downloads }.to nap(5)
      end

      it "hops to create_vm_pool once the image is activated" do
        BootImage.create(vm_host_id: vm_host.id, name: "github-ubuntu-2204", version: "1", activated_at: Time.now, size_gib: 0)
        expect { gr_test.wait_image_downloads }.to hop("create_vm_pool")
      end
    end
  end

  describe "#create_vm_pool" do
    it "creates pool and hops to wait_vm_pool_to_be_ready" do
      label_data = Github.runner_labels["ubicloud-standard-2-ubuntu-2204"]
      expect(Prog::Vm::VmPool).to receive(:assemble)
        .with(hash_including(size: 2, vm_size: label_data["vm_size"]))
        .and_return(instance_double(Strand, subject: instance_double(VmPool, id: 12345)))
      expect { gr_test.create_vm_pool }.to hop("wait_vm_pool_to_be_ready")
    end
  end

  describe "#wait_vm_pool_to_be_ready" do
    it "verifies the systemd units and slices of the pool VMs and pushes VmHostSlices when the pool is ready" do
      pool = VmPool.create(size: 1, vm_size: "standard-2", boot_image: "github-ubuntu-2204", storage_size_gib: 86, location_id: Location::GITHUB_RUNNERS_ID)
      vm_host = create_vm_host
      vm = create_vm(pool_id: pool.id, provisioned_at: Time.now, vm_host_id: vm_host.id)
      slice = create_vm_host_slice(name: "standard_#{vm.inhost_name}", vm_host_id: vm_host.id)
      vm.update(vm_host_slice_id: slice.id)
      refresh_frame(gr_test, new_values: {"vm_pool_id" => pool.id})
      expect(VmPool).to receive(:[]).with(pool.id).and_return(pool)

      vm_service, dnsmasq_service = ["#{vm.inhost_name}.service", "#{vm.inhost_name}-dnsmasq.service"]
      host_sshable = pool.vms.first.vm_host.sshable
      expect(host_sshable).to receive(:_cmd).with("systemctl show -p LoadState -p ActiveState -p NeedDaemonReload -p ControlGroup -p MainPID #{vm_service} #{dnsmasq_service} #{slice.inhost_name}").and_return(
        ["/#{slice.inhost_name}/#{vm_service}", "/#{slice.inhost_name}/#{dnsmasq_service}", "/#{slice.inhost_name}"].map { |cgroup|
          "MainPID=1234\nLoadState=loaded\nActiveState=active\nNeedDaemonReload=no\nControlGroup=#{cgroup}\n"
        }.join("\n"),
      )
      expect(host_sshable).to receive(:_cmd).with("cat /proc/1234/cgroup").and_return("0::/#{slice.inhost_name}/#{vm_service}\n")

      expect { gr_test.wait_vm_pool_to_be_ready }.to hop("start", "Test::VmHostSlices") {
        it.strand_update_args[:stack].first.values_at("slice_ids", "link") == [[slice.id], ["Test::GithubRunner", "trigger_test_run"]]
      }
      expect(pool.reload.size).to eq(0)
    end

    it "naps if the vm in the pool not provisioned yet" do
      pool = instance_double(VmPool, size: 1)
      expect(VmPool).to receive(:[]).and_return(pool)
      expect(pool).to receive(:vms_dataset).and_return(instance_double(Sequel::Dataset, exclude: []))
      expect { gr_test.wait_vm_pool_to_be_ready }.to nap(10)
    end
  end

  describe "#trigger_test_run" do
    it "triggers test run and stores run id from response" do
      allow(ENV).to receive(:[]).and_call_original
      expect(ENV).to receive(:[]).with("GITHUB_RUN_ID").and_return("12345")
      expect(client).to receive(:post).with(
        "repos/tahcloud/github-e2e-tests-metal/actions/workflows/test.yml/dispatches",
        {ref: "main", inputs: {triggered_by: "12345", provider: "metal", runners: gr_test.frame["labels"].to_json}, return_run_details: true},
      ).and_return({workflow_run_id: 123456789})
      expect { gr_test.trigger_test_run }.to hop("check_test_run")
    end

    it "hops to clean_resources when trigger fails" do
      allow(ENV).to receive(:[]).and_call_original
      expect(ENV).to receive(:[]).with("GITHUB_RUN_ID").and_return("12345")
      expect(client).to receive(:post).with(
        "repos/tahcloud/github-e2e-tests-metal/actions/workflows/test.yml/dispatches",
        {ref: "main", inputs: {triggered_by: "12345", provider: "metal", runners: gr_test.frame["labels"].to_json}, return_run_details: true},
      ).and_return(false)
      expect { gr_test.trigger_test_run }.to hop("clean_resources")
    end
  end

  describe "#check_test_run" do
    before { refresh_frame(gr_test, new_values: {"test_run_id" => 99}) }

    it "hops to clean_resources on success" do
      expect(client).to receive(:workflow_run).with("tahcloud/github-e2e-tests-metal", 99)
        .and_return(sawyer_resource({conclusion: "success"}))
      expect { gr_test.check_test_run }.to hop("clean_resources")
    end

    it "naps when conclusion is nil" do
      expect(client).to receive(:workflow_run).with("tahcloud/github-e2e-tests-metal", 99)
        .and_return(sawyer_resource({conclusion: nil}))
      expect { gr_test.check_test_run }.to nap(15)
    end

    it "naps when conclusion is in_progress" do
      expect(client).to receive(:workflow_run).with("tahcloud/github-e2e-tests-metal", 99)
        .and_return(sawyer_resource({conclusion: "in_progress"}))
      expect { gr_test.check_test_run }.to nap(15)
    end

    it "hops to clean_resources on failure" do
      expect(client).to receive(:workflow_run).with("tahcloud/github-e2e-tests-metal", 99)
        .and_return(sawyer_resource({conclusion: "failure"}))
      expect { gr_test.check_test_run }.to hop("clean_resources")
    end

    describe "with gcp provider" do
      let(:gcp_location) { Location.create(name: "gcp-europe-west3", provider: "gcp", project_id: gr_test.customer_project_id, display_name: "gcp-e2e", ui_name: "gcp-e2e", visible: true) }

      before do
        refresh_frame(gr_test, new_values: {"provider" => "gcp", "labels" => ["ubicloud-premium-8-ubuntu-2204", "ubicloud-premium-8-ubuntu-2404"]})
        allow(Config).to receive(:github_runner_gcp_location_id).and_return(gcp_location.id)
      end

      def create_runner(label, location_id)
        vm = create_vm(location_id:)
        GithubRunner.create(repository_name: "test-repo", label:, vm_id: vm.id, location_id:)
      end

      it "records the labels of runners on GCP while the run goes on" do
        create_runner("ubicloud-premium-8-ubuntu-2204", gcp_location.id)
        create_runner("ubicloud-standard-2-ubuntu-2204", Location::GITHUB_RUNNERS_ID)
        expect(client).to receive(:workflow_run).and_return({conclusion: "in_progress"})
        expect { gr_test.check_test_run }.to nap(15)
        expect(gr_test.gcp_runner_labels).to eq(["ubicloud-premium-8-ubuntu-2204"])
        expect(gr_test.fail_message).to be_nil
      end

      it "fails the test when a runner runs outside GCP" do
        create_runner("ubicloud-premium-8-ubuntu-2404", Location::GITHUB_RUNNERS_ID)
        expect(client).to receive(:workflow_run).and_return({conclusion: "in_progress"})
        expect { gr_test.check_test_run }.to nap(15)
        expect(gr_test.fail_message).to eq("Runners ran outside GCP for ubicloud-premium-8-ubuntu-2404")
      end

      it "passes when a runner of every label ran on GCP" do
        refresh_frame(gr_test, new_values: {"gcp_runner_labels" => ["ubicloud-premium-8-ubuntu-2204"]})
        create_runner("ubicloud-premium-8-ubuntu-2404", gcp_location.id)
        expect(client).to receive(:workflow_run).and_return({conclusion: "success"})
        expect { gr_test.check_test_run }.to hop("clean_resources")
        expect(gr_test.fail_message).to be_nil
      end

      it "fails the test when a label never ran on GCP" do
        refresh_frame(gr_test, new_values: {"gcp_runner_labels" => ["ubicloud-premium-8-ubuntu-2204"]})
        expect(client).to receive(:workflow_run).and_return({conclusion: "success"})
        expect { gr_test.check_test_run }.to hop("clean_resources")
        expect(gr_test.fail_message).to eq("No runner ran on GCP for ubicloud-premium-8-ubuntu-2404")
      end
    end
  end

  describe "#clean_resources" do
    it "waits runners to finish their jobs" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      GithubRunner.create(repository_name: "test-repo", label: "ubicloud")
      expect { gr_test.clean_resources }.to nap(15)
    end

    it "waits vm pools to be destroyed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      pool = Prog::Vm::VmPool.assemble(size: 1, vm_size: "standard-2", location_id: Location::HETZNER_FSN1_ID, boot_image: "github-ubuntu-2204", storage_size_gib: 86, arch: "x64").subject
      expect(VmPool).to receive(:[]).and_return(pool)
      expect { gr_test.clean_resources }.to nap(15)
    end

    it "waits repositories to be destroyed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      installation = GithubInstallation.create(installation_id: 123, name: "test-user", type: "User")
      repo = Prog::Github::GithubRepositoryNexus.assemble(installation, "ubicloud/ubicloud", "master").subject
      expect { gr_test.clean_resources }.to nap(15)
      expect(repo.destroy_set?).to be(true)
    end

    it "waits private subnets of the installation to be destroyed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      installation = GithubInstallation.first(project_id: gr_test.customer_project_id)
      ps = Prog::Vnet::SubnetNexus.assemble(installation.project_id, allow_only_ssh: true).subject
      installation.add_private_subnet(ps)
      expect { gr_test.clean_resources }.to nap(15)
      expect(ps.destroy_set?).to be(true)
    end

    it "waits the GCP runner subnet to be destroyed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      ps = Prog::Vnet::SubnetNexus.assemble(gr_test.customer_project_id, name: PrivateSubnet::GCP_GITHUB_RUNNER_SUBNET_NAME, allow_only_ssh: true).subject
      firewall = ps.firewalls.first
      expect(Config).to receive(:github_runner_gcp_private_subnet_id).and_return(ps.id)
      expect { gr_test.clean_resources }.to nap(15)
      expect(ps.destroy_set?).to be(true)
      expect(firewall).not_to exist
    end

    it "waits the VPC of the GCP runner location to be destroyed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      location = Location.create(name: "gcp-europe-west3", provider: "gcp", project_id: gr_test.customer_project_id, display_name: "gcp-e2e", ui_name: "gcp-e2e", visible: true)
      GcpVpc.create(project_id: gr_test.customer_project_id, location_id: location.id, name: "ubicloud-vpc")
      expect(Config).to receive(:github_runner_gcp_location_id).and_return(location.id)
      expect(Clog).to receive(:emit).with("Waiting GCP runner VPC to be destroyed").and_call_original
      expect { gr_test.clean_resources }.to nap(15)
    end

    it "cleans resources and hop finish" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      expect(GithubRunner).to receive(:any?).and_return(false)
      expect(VmPool).to receive(:[]).with(anything).and_return(instance_double(VmPool, vms: [], incr_destroy: nil))
      expect(Project).to receive(:[]).with(anything).and_return(instance_double(Project, destroy: nil, update: nil, billing_info: instance_double(BillingInfo, delete: nil))).at_least(:once)
      expect { gr_test.clean_resources }.to hop("finish")
    end

    it "cleans resources and hop failed" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10, "fail_message" => "Failed test"})
      expect(client).to receive(:cancel_workflow_run).with("tahcloud/github-e2e-tests-metal", 10)
      expect(GithubRunner).to receive(:any?).and_return(false)
      expect(VmPool).to receive(:[]).with(anything).and_return(instance_double(VmPool, vms: [instance_double(Vm)], incr_destroy: nil))
      expect(Project).to receive(:[]).with(anything).and_return(nil).at_least(:once)
      expect { gr_test.clean_resources }.to hop("failed")
    end

    it "skips cancel when no test_run_id" do
      expect(client).not_to receive(:cancel_workflow_run)
      expect(GithubRunner).to receive(:any?).and_return(true)
      expect { gr_test.clean_resources }.to nap(15)
    end

    it "handles already cancelled workflow run" do
      refresh_frame(gr_test, new_values: {"test_run_id" => 10})
      expect(client).to receive(:cancel_workflow_run).and_raise(Octokit::Error)
      expect(GithubRunner).to receive(:any?).and_return(true)
      expect { gr_test.clean_resources }.to nap(15)
    end
  end

  describe "finish" do
    it "finish" do
      expect { gr_test.finish }.to exit({"msg" => "GithubRunner tests are finished!"})
    end
  end

  describe "failed" do
    it "finish" do
      expect { gr_test.failed }.to nap(15)
    end
  end
end

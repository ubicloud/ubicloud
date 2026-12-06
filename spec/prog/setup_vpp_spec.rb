# frozen_string_literal: true

require "aws-sdk-s3"
require_relative "../model/spec_helper"

RSpec.describe Prog::SetupVpp do
  subject(:sv) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable" => enable}], prog: "SetupVpp"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }
  let(:enable) { true }
  let(:page_tag_parts) { ["VppSetupFailed", vmh.ubid] }
  let(:url_presigner) { instance_double(Aws::S3::Presigner) }
  let(:s3_client) { instance_double(Aws::S3::Client) }
  let(:r2_url) { "https://r2.example.com/vpp.tar.gz" }
  let(:params_json) do
    {
      "version" => described_class::VERSION,
      "url" => r2_url,
      "sha256" => described_class::SHA256[["ubuntu-24.04", "x64"]],
      "main_cpu" => 0,
      "worker_cpus" => [3, 7],
    }.to_json
  end

  before do
    vmh.update(os_version: "ubuntu-24.04", arch: "x64", accepts_slices: true, total_cores: 4, total_cpus: 8, used_cores: 1)
    (0..7).each do |cpu|
      VmHostCpu.create(vm_host_id: vmh.id, cpu_number: cpu, core_number: cpu % 4, io: cpu % 4 == 0)
    end
  end

  def ssh_error(stderr)
    Sshable::SshError.new("setup-vpp", "", stderr, 1, nil)
  end

  def expect_r2_url
    allow(Config).to receive(:ubicloud_images_r2_bucket_name).and_return("images-bucket")
    allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
    allow(Aws::S3::Presigner).to receive(:new).with(client: s3_client).and_return(url_presigner)
    key = "vpp-ubuntu-24.04-x64-#{described_class::VERSION}.tar.gz"
    expect(url_presigner).to receive(:presigned_url)
      .with(:get_object, hash_including(bucket: "images-bucket", key:))
      .and_return(r2_url)
  end

  def mark_reserved_cpus
    VmHostCpu.where(vm_host_id: vmh.id, cpu_number: [3, 7]).update(vpp: true)
    vmh.update(used_cores: 2)
  end

  describe "#start" do
    it "hops to reserve_cpus under a deadline when enabling" do
      expect { sv.start }.to hop("reserve_cpus")
      expect(Time.new(sv.deadline_at)).to be_within(5).of(Time.now + 10 * 60)
    end

    context "when disabling" do
      let(:enable) { false }

      it "hops to prepare_uninstall" do
        expect { sv.start }.to hop("prepare_uninstall")
      end
    end
  end

  describe "#reserve_cpus" do
    it "reserves the highest whole free core, then hops to install" do
      expect { sv.reserve_cpus }.to hop("install")
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).select_order_map(:cpu_number)).to eq([3, 7])
      expect(vmh.reload.used_cores).to eq(2)
    end

    it "skips a core with a cpu in a slice" do
      slice = create_vm_host_slice(vm_host_id: vmh.id)
      VmHostCpu.where(vm_host_id: vmh.id, cpu_number: 7).update(vm_host_slice_id: slice.id)

      expect { sv.reserve_cpus }.to hop("install")
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).select_order_map(:cpu_number)).to eq([2, 6])
      expect(vmh.reload.used_cores).to eq(2)
    end

    it "pages when no whole core is free" do
      slice = create_vm_host_slice(vm_host_id: vmh.id)
      VmHostCpu.where(vm_host_id: vmh.id, cpu_number: [1, 2, 3]).update(vm_host_slice_id: slice.id)

      expect { sv.reserve_cpus }.to exit({"msg" => "vpp install failed"})
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
      expect(vmh.reload.used_cores).to eq(1)
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("no free core for the VPP workers")
    end

    it "pages when the host has no spare core" do
      vmh.update(used_cores: 4)

      expect { sv.reserve_cpus }.to exit({"msg" => "vpp install failed"})
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
      expect(vmh.reload.used_cores).to eq(4)
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("no free core for the VPP workers")
    end

    it "pages when the host has no core numbers" do
      VmHostCpu.where(vm_host_id: vmh.id).update(core_number: nil)

      expect { sv.reserve_cpus }.to exit({"msg" => "vpp install failed"})
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
      expect(vmh.reload.used_cores).to eq(1)
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("no free core for the VPP workers")
    end

    it "keeps an existing reservation" do
      mark_reserved_cpus

      expect { sv.reserve_cpus }.to hop("install")
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).select_order_map(:cpu_number)).to eq([3, 7])
      expect(vmh.reload.used_cores).to eq(2)
    end

    it "pages without marking cpus when the host has no VPP package" do
      vmh.update(os_version: "ubuntu-20.04")
      expect(sv.sshable).not_to receive(:_cmd)

      expect { sv.reserve_cpus }.to exit({"msg" => "vpp install failed"})
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
      expect(vmh.reload.used_cores).to eq(1)
      page = Page.from_tag_parts(*page_tag_parts)
      expect(page.summary).to eq("#{vmh.ubid} could not install VPP")
      expect(page.details["stderr"]).to eq("no VPP #{described_class::VERSION} package for ubuntu-20.04 x64")
    end

    it "pages without marking cpus when the host does not accept slices" do
      vmh.update(accepts_slices: false)

      expect { sv.reserve_cpus }.to exit({"msg" => "vpp install failed"})
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
      expect(vmh.reload.used_cores).to eq(1)
      page = Page.from_tag_parts(*page_tag_parts)
      expect(page.summary).to eq("#{vmh.ubid} could not install VPP")
      expect(page.details["stderr"]).to eq("host does not accept slices, so its VMs cannot be kept off the VPP cpus")
    end
  end

  describe "#install" do
    before do
      mark_reserved_cpus
    end

    it "installs VPP on the io cpu with the reserved workers, then records it" do
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json) do
        expect(vmh.reload.vpp_version).to be_nil
      end

      expect { sv.install }.to exit({"msg" => "vpp installed"})
      expect(vmh.reload.vpp_version).to eq(described_class::VERSION)
    end

    it "pages, withdraws the recorded version, and keeps the reservation when the install fails" do
      vmh.update(vpp_version: described_class::VERSION)
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
        .and_raise(ssh_error("vpp: cannot start"))

      expect { sv.install }.to exit({"msg" => "vpp install failed"})
      expect(vmh.reload.vpp_version).to be_nil
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).select_order_map(:cpu_number)).to eq([3, 7])
      expect(vmh.reload.used_cores).to eq(2)
      page = Page.from_tag_parts(*page_tag_parts)
      expect(page.summary).to eq("#{vmh.ubid} could not install VPP")
      expect(page.details["stderr"]).to eq("vpp: cannot start")
    end

    it "pages with the timeout message when the SSH call times out" do
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
        .and_raise(Sshable::SshTimeout.new("sudo host/bin/setup-vpp install", "", "", nil, nil))

      expect { sv.install }.to exit({"msg" => "vpp install failed"})
      expect(vmh.reload.vpp_version).to be_nil
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("command timed out: sudo host/bin/setup-vpp install")
    end

    it "keeps only the end of a long error in the page" do
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
        .and_raise(ssh_error("x" * 1000 + "y" * 2000))

      expect { sv.install }.to exit({"msg" => "vpp install failed"})
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("y" * 2000)
    end

    it "drops invalid bytes from a short error in the page" do
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
        .and_raise(ssh_error("bad \xFF byte".dup.force_encoding(Encoding::UTF_8)))

      expect { sv.install }.to exit({"msg" => "vpp install failed"})
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("bad  byte")
    end

    it "keeps the last whole characters of a multibyte error" do
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
        .and_raise(ssh_error("\u20AC" * 1000))

      expect { sv.install }.to exit({"msg" => "vpp install failed"})
      stderr = Page.from_tag_parts(*page_tag_parts).details["stderr"]
      expect(stderr).to eq("\u20AC" * 666)
      expect(stderr.bytesize).to be <= 2000
    end

    it "resolves an earlier failure page once the install succeeds" do
      page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
      expect_r2_url
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)

      expect { sv.install }.to exit({"msg" => "vpp installed"})
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end
  end

  describe "#prepare_uninstall" do
    def put_vm_in_subnet(vpp:)
      project = Project.create(name: "vpp-test")
      subnet = PrivateSubnet.create(name: "prepare-uninstall-ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "1.1.1.0/26", state: "waiting", project_id: project.id, vpp:)
      vm = create_vm(vm_host_id: vmh.id, project_id: project.id)
      Nic.create(private_subnet_id: subnet.id, vm_id: vm.id, private_ipv6: "fd10:9b0b:6b4b:8fbb:abc::", private_ipv4: "10.0.0.1", mac: "00:00:00:00:00:00", name: "default-nic", state: "active")
    end

    it "gives up when the host's location has VPP subnets enabled" do
      vmh.update(vpp_version: described_class::VERSION)
      vmh.location.update(vpp_subnets: true)
      expect(sv.sshable).not_to receive(:_cmd)

      expect { sv.prepare_uninstall }.to exit({"msg" => "vpp uninstall failed"})
      expect(vmh.reload.vpp_version).to eq(described_class::VERSION)
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("hetzner-fsn1 has VPP subnets enabled")
    end

    it "gives up when the host runs VMs in VPP subnets" do
      vmh.update(vpp_version: described_class::VERSION)
      put_vm_in_subnet(vpp: true)
      expect(sv.sshable).not_to receive(:_cmd)

      expect { sv.prepare_uninstall }.to exit({"msg" => "vpp uninstall failed"})
      expect(vmh.reload.vpp_version).to eq(described_class::VERSION)
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("host runs VMs in VPP subnets")
    end

    it "clears the recorded version, then hops to uninstall when the host is clear" do
      vmh.update(vpp_version: described_class::VERSION)
      put_vm_in_subnet(vpp: false)

      expect { sv.prepare_uninstall }.to hop("uninstall")
      expect(vmh.reload.vpp_version).to be_nil
    end
  end

  describe "#uninstall" do
    it "uninstalls VPP, releases the reserved cpus, and lowers used_cores" do
      mark_reserved_cpus
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")

      expect { sv.uninstall }.to exit({"msg" => "vpp uninstalled"})
      expect(vmh.reload.used_cores).to eq(1)
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(0)
    end

    it "leaves used_cores alone when nothing is reserved" do
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")

      expect { sv.uninstall }.to exit({"msg" => "vpp uninstalled"})
      expect(vmh.reload.used_cores).to eq(1)
    end

    it "pages and keeps the reservation when the uninstall fails" do
      mark_reserved_cpus
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")
        .and_raise(ssh_error("unit is stuck"))

      expect { sv.uninstall }.to exit({"msg" => "vpp uninstall failed"})
      expect(vmh.reload.used_cores).to eq(2)
      expect(VmHostCpu.where(vm_host_id: vmh.id, vpp: true).count).to eq(2)
      expect(Page.from_tag_parts(*page_tag_parts).summary).to eq("#{vmh.ubid} could not uninstall VPP")
    end

    it "pages with the timeout message when the uninstall SSH call times out" do
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")
        .and_raise(Sshable::SshTimeout.new("sudo host/bin/setup-vpp uninstall", "", "", nil, nil))

      expect { sv.uninstall }.to exit({"msg" => "vpp uninstall failed"})
      expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("command timed out: sudo host/bin/setup-vpp uninstall")
    end

    it "resolves an earlier failure page once the uninstall succeeds" do
      page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
      expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")

      expect { sv.uninstall }.to exit({"msg" => "vpp uninstalled"})
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end
  end
end

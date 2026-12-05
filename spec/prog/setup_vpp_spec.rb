# frozen_string_literal: true

require "aws-sdk-s3"
require_relative "../model/spec_helper"

RSpec.describe Prog::SetupVpp do
  subject(:sv) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable" => enable}], prog: "SetupVpp"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }
  let(:page_tag_parts) { ["VppSetupFailed", vmh.ubid] }
  let(:url_presigner) { instance_double(Aws::S3::Presigner) }
  let(:s3_client) { instance_double(Aws::S3::Client) }
  let(:r2_url) { "https://r2.example.com/vpp.tar.gz" }
  let(:params_json) do
    {
      "version" => described_class::VERSION,
      "url" => r2_url,
      "sha256" => described_class::SHA256[["ubuntu-24.04", "x64"]],
      "main_core" => 2,
    }.to_json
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

  describe "#start" do
    context "when enabling" do
      let(:enable) { true }

      before do
        vmh.update(os_version: "ubuntu-24.04", arch: "x64")
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: 0, io: false)
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: 2, io: true)
        VmHostCpu.create(vm_host_id: vmh.id, cpu_number: 3, io: true)
      end

      it "installs VPP under a deadline, then records it" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json) do
          expect(vmh.reload.vpp_version).to be_nil
        end

        expect { sv.start }.to exit({"msg" => "vpp installed"})
        expect(sv.deadline_at).not_to be_nil
        expect(vmh.reload.vpp_version).to eq(described_class::VERSION)
      end

      it "pages and returns without recording it when the install fails" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
          .and_raise(ssh_error("vpp: cannot start"))

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        expect(vmh.reload.vpp_version).to be_nil
        page = Page.from_tag_parts(*page_tag_parts)
        expect(page.summary).to eq("#{vmh.ubid} could not install VPP")
        expect(page.details["stderr"]).to eq("vpp: cannot start")
      end

      it "pages with the timeout message when the SSH call times out" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
          .and_raise(Sshable::SshTimeout.new("sudo host/bin/setup-vpp install", "", "", nil, nil))

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        expect(vmh.reload.vpp_version).to be_nil
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("command timed out: sudo host/bin/setup-vpp install")
      end

      it "pages without calling the host when it has no VPP package" do
        vmh.update(os_version: "ubuntu-20.04")
        expect(sv.sshable).not_to receive(:_cmd)

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        expect(vmh.reload.vpp_version).to be_nil
        page = Page.from_tag_parts(*page_tag_parts)
        expect(page.summary).to eq("#{vmh.ubid} could not install VPP")
        expect(page.details["stderr"]).to eq("no VPP #{described_class::VERSION} package for ubuntu-20.04 x64")
      end

      it "keeps only the end of a long error in the page" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
          .and_raise(ssh_error("x" * 1000 + "y" * 2000))

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("y" * 2000)
      end

      it "drops invalid bytes from a short error in the page" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
          .and_raise(ssh_error("bad \xFF byte".dup.force_encoding(Encoding::UTF_8)))

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("bad  byte")
      end

      it "keeps the last whole characters of a multibyte error" do
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)
          .and_raise(ssh_error("\u20AC" * 1000))

        expect { sv.start }.to exit({"msg" => "vpp install failed"})
        stderr = Page.from_tag_parts(*page_tag_parts).details["stderr"]
        expect(stderr).to eq("\u20AC" * 666)
        expect(stderr.bytesize).to be <= 2000
      end

      it "resolves an earlier failure page once the install succeeds" do
        page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
        expect_r2_url
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp install", stdin: params_json)

        expect { sv.start }.to exit({"msg" => "vpp installed"})
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
    end

    context "when disabling" do
      let(:enable) { false }

      it "uninstalls VPP, then clears the record" do
        vmh.update(vpp_version: described_class::VERSION)
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")

        expect { sv.start }.to exit({"msg" => "vpp uninstalled"})
        expect(vmh.reload.vpp_version).to be_nil
      end

      it "pages and leaves the record when the uninstall fails" do
        vmh.update(vpp_version: described_class::VERSION)
        expect(sv.sshable).to receive(:_cmd).with("sudo host/bin/setup-vpp uninstall")
          .and_raise(ssh_error("unit is stuck"))

        expect { sv.start }.to exit({"msg" => "vpp uninstall failed"})
        expect(vmh.reload.vpp_version).to eq(described_class::VERSION)
        expect(Page.from_tag_parts(*page_tag_parts).summary).to eq("#{vmh.ubid} could not uninstall VPP")
      end
    end
  end
end

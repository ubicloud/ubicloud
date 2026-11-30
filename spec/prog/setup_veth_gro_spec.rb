# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupVethGro do
  subject(:svg) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable" => enable}], prog: "SetupVethGro"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }
  let(:page_tag_parts) { ["VethGroFailed", vmh.ubid] }

  def ssh_error(stderr)
    Sshable::SshError.new("setup-veth-gro", "", stderr, 1, nil)
  end

  describe "#start" do
    context "when enabling" do
      let(:enable) { true }

      it "installs veth GRO under a deadline, then records it" do
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install") do
          expect(vmh.reload.veth_gro_enabled).to be false
        end

        expect { svg.start }.to exit({"msg" => "veth gro installed"})
        expect(svg.deadline_at).not_to be_nil
        expect(vmh.reload.veth_gro_enabled).to be true
      end

      it "pages and returns without recording it when the install fails" do
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install")
          .and_raise(ssh_error("ethtool: Operation not supported"))

        expect { svg.start }.to exit({"msg" => "veth gro install failed"})
        expect(vmh.reload.veth_gro_enabled).to be false
        page = Page.from_tag_parts(*page_tag_parts)
        expect(page.summary).to eq("#{vmh.ubid} could not install veth GRO")
        expect(page.details["stderr"]).to eq("ethtool: Operation not supported")
      end

      it "keeps only the end of a long error in the page" do
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install")
          .and_raise(ssh_error("x" * 1000 + "y" * 2000))

        expect { svg.start }.to exit({"msg" => "veth gro install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("y" * 2000)
      end

      it "drops invalid bytes from a short error in the page" do
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install")
          .and_raise(ssh_error("bad \xFF byte".dup.force_encoding(Encoding::UTF_8)))

        expect { svg.start }.to exit({"msg" => "veth gro install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("bad  byte")
      end

      it "keeps the last whole characters of a multibyte error" do
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install")
          .and_raise(ssh_error("\u20AC" * 1000))

        expect { svg.start }.to exit({"msg" => "veth gro install failed"})
        stderr = Page.from_tag_parts(*page_tag_parts).details["stderr"]
        expect(stderr).to eq("\u20AC" * 666)
        expect(stderr.bytesize).to be <= 2000
      end

      it "resolves an earlier failure page once the install succeeds" do
        page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro install")

        expect { svg.start }.to exit({"msg" => "veth gro installed"})
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
    end

    context "when disabling" do
      let(:enable) { false }

      it "uninstalls veth GRO, then records it" do
        vmh.update(veth_gro_enabled: true)
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro uninstall")

        expect { svg.start }.to exit({"msg" => "veth gro uninstalled"})
        expect(vmh.reload.veth_gro_enabled).to be false
      end

      it "pages and leaves the record when the uninstall fails" do
        vmh.update(veth_gro_enabled: true)
        expect(svg.sshable).to receive(:_cmd).with("sudo host/bin/setup-veth-gro uninstall")
          .and_raise(ssh_error("ethtool failed"))

        expect { svg.start }.to exit({"msg" => "veth gro uninstall failed"})
        expect(vmh.reload.veth_gro_enabled).to be true
        expect(Page.from_tag_parts(*page_tag_parts).summary).to eq("#{vmh.ubid} could not uninstall veth GRO")
      end
    end
  end
end

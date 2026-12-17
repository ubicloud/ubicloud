# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupKtlsGuard do
  subject(:skg) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable" => enable}], prog: "SetupKtlsGuard"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }
  let(:page_tag_parts) { ["KtlsGuardFailed", vmh.ubid] }

  def ssh_error(stderr)
    Sshable::SshError.new("setup-ktls-guard", "", stderr, 1, nil)
  end

  describe "#start" do
    context "when enabling" do
      let(:enable) { true }

      it "installs the kTLS guard under a deadline, then records it" do
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install") do
          expect(vmh.reload.ktls_guard).to eq(0b00)
          "installed\n"
        end

        expect { skg.start }.to exit({"msg" => "ktls guard installed"})
        expect(skg.deadline_at).not_to be_nil
        expect(vmh.reload.ktls_guard).to eq(described_class::INSTALLED)
      end

      it "pages and returns without recording it when the install fails" do
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_raise(ssh_error("host-ebpf: attach to security_socket_setsockopt: not supported"))

        expect { skg.start }.to exit({"msg" => "ktls guard install failed"})
        expect(vmh.reload.ktls_guard).to eq(0b00)
        page = Page.from_tag_parts(*page_tag_parts)
        expect(page.summary).to eq("#{vmh.ubid} could not install the kTLS guard")
        expect(page.details["stderr"]).to eq("host-ebpf: attach to security_socket_setsockopt: not supported")
      end

      it "keeps only the end of a long error in the page" do
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_raise(ssh_error("x" * 1000 + "y" * 2000))

        expect { skg.start }.to exit({"msg" => "ktls guard install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("y" * 2000)
      end

      it "drops invalid bytes from a short error in the page" do
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_raise(ssh_error("bad \xFF byte".dup.force_encoding(Encoding::UTF_8)))

        expect { skg.start }.to exit({"msg" => "ktls guard install failed"})
        expect(Page.from_tag_parts(*page_tag_parts).details["stderr"]).to eq("bad  byte")
      end

      it "keeps the last whole characters of a multibyte error" do
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_raise(ssh_error("\u20AC" * 1000))

        expect { skg.start }.to exit({"msg" => "ktls guard install failed"})
        stderr = Page.from_tag_parts(*page_tag_parts).details["stderr"]
        expect(stderr).to eq("\u20AC" * 666)
        expect(stderr.bytesize).to be <= 2000
      end

      it "resolves an earlier failure page once the install succeeds" do
        page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install").and_return("installed\n")

        expect { skg.start }.to exit({"msg" => "ktls guard installed"})
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end

      it "records no guard and returns without paging on a fixed kernel" do
        vmh.update(ktls_guard: described_class::INSTALLED)
        page = Prog::PageNexus.assemble("failed", page_tag_parts, vmh.ubid, resource_id: vmh.id).subject
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_return("not needed: kernel 6.12.122+deb13-amd64 has the fix\n")

        expect { skg.start }.to exit({"msg" => "ktls guard not needed: kernel 6.12.122+deb13-amd64 has the fix"})
        expect(vmh.reload.ktls_guard).to eq(described_class::NOT_NEEDED)
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end

      it "records a guard left on a fixed kernel, for an uninstall to remove" do
        vmh.update(ktls_guard: described_class::INSTALLED)
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard install")
          .and_return("not needed, still installed: kernel 6.12.122+deb13-amd64 has the fix\n")

        expect { skg.start }.to exit({"msg" => "ktls guard not needed, still installed: kernel 6.12.122+deb13-amd64 has the fix"})
        expect(vmh.reload.ktls_guard).to eq(0b11)
      end
    end

    context "when disabling" do
      let(:enable) { false }

      it "uninstalls the kTLS guard, then records it" do
        vmh.update(ktls_guard: described_class::INSTALLED)
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard uninstall")

        expect { skg.start }.to exit({"msg" => "ktls guard uninstalled"})
        expect(vmh.reload.ktls_guard).to eq(0b00)
      end

      it "removes a guard left on a fixed kernel, and keeps the record that it is not needed" do
        vmh.update(ktls_guard: 0b11)
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard uninstall")

        expect { skg.start }.to exit({"msg" => "ktls guard uninstalled"})
        expect(vmh.reload.ktls_guard).to eq(described_class::NOT_NEEDED)
      end

      it "pages and leaves the record when the uninstall fails" do
        vmh.update(ktls_guard: described_class::INSTALLED)
        expect(skg.sshable).to receive(:_cmd).with("sudo host/bin/setup-ktls-guard uninstall")
          .and_raise(ssh_error("systemctl failed"))

        expect { skg.start }.to exit({"msg" => "ktls guard uninstall failed"})
        expect(vmh.reload.ktls_guard).to eq(described_class::INSTALLED)
        expect(Page.from_tag_parts(*page_tag_parts).summary).to eq("#{vmh.ubid} could not uninstall the kTLS guard")
      end
    end
  end
end

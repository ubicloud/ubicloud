# frozen_string_literal: true

require_relative "../lib/ktls_guard_setup"

RSpec.describe KtlsGuardSetup do
  subject(:kgs) { described_class.new }

  let(:install_dir) { "/opt/ktls-guard-#{described_class::VERSION}" }
  let(:bin) { "#{install_dir}/ktls-guard" }
  let(:tarball) { "#{install_dir}/ktls-guard.tar.gz" }
  let(:unit) { "/etc/systemd/system/ktls-guard.service" }
  let(:lock) { instance_double(File) }
  let(:calls) { [] }

  def expect_lock
    expect(File).to receive(:open).with(described_class::LOCK_PATH, File::RDWR | File::CREAT).and_yield(lock)
    expect(lock).to receive(:flock).with(File::LOCK_EX) { calls << :lock }
  end

  def expect_debian_kernel(release)
    expect(File).to receive(:read).with("/proc/version_signature").and_raise(Errno::ENOENT)
    expect(kgs).to receive(:_run_command).with("uname -r") do
      calls << :kernel
      "#{release}\n"
    end
  end

  def expect_ubuntu_kernel(signature)
    expect(File).to receive(:read).with("/proc/version_signature") do
      calls << :kernel
      "#{signature}\n"
    end
    expect(kgs).not_to receive(:_run_command).with("uname -r")
  end

  describe "#install" do
    it "downloads, writes the unit, and restarts it under the lock, in order" do
      expect_ubuntu_kernel("Ubuntu 6.8.0-155.155-generic 6.8.12")
      expect_lock
      expect(kgs).to receive(:download_binary) { calls << :download }
      expect(kgs).to receive(:write_unit) { calls << :unit }
      expect(kgs).to receive(:_run_command).with("systemctl daemon-reload") { calls << :reload }
      expect(kgs).to receive(:_run_command).with("systemctl enable ktls-guard.service") { calls << :enable }
      expect(kgs).to receive(:_run_command).with("systemctl restart ktls-guard.service") { calls << :restart }

      expect(kgs.install).to eq("installed")
      expect(calls).to eq([:kernel, :lock, :download, :unit, :reload, :enable, :restart])
    end

    it "fails without enabling the unit when the download fails" do
      expect_debian_kernel("6.12.117+deb13-amd64")
      expect_lock
      expect(kgs).to receive(:download_binary).and_raise(RuntimeError, "Invalid SHA-256 digest")
      expect(kgs).not_to receive(:write_unit)

      expect { kgs.install }.to raise_error(RuntimeError, "Invalid SHA-256 digest")
    end
  end

  describe "#install on a fixed kernel" do
    it "says it is not needed, and leaves the host as it is" do
      expect_debian_kernel("6.12.122+deb13-amd64")
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(kgs).not_to receive(:uninstall)
      expect(kgs).not_to receive(:download_binary)

      expect(kgs.install).to eq("not needed: kernel 6.12.122+deb13-amd64 has the fix")
    end

    it "says when a guard from before the reboot is still installed" do
      expect_debian_kernel("6.12.122+deb13-amd64")
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      expect(kgs).not_to receive(:uninstall)

      expect(kgs.install).to eq("not needed, still installed: kernel 6.12.122+deb13-amd64 has the fix")
    end

    it "identifies an Ubuntu kernel by its version signature" do
      stub_const("#{described_class}::FIXED_UBUNTU", {"6.8.0" => [160, 161]}.freeze)
      expect_ubuntu_kernel("Ubuntu 6.8.0-160.161-generic 6.8.12")
      expect(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(kgs).not_to receive(:download_binary)

      expect(kgs.install).to eq("not needed: kernel Ubuntu 6.8.0-160.161-generic 6.8.12 has the fix")
    end
  end

  describe "#version_signature" do
    it "reads the version signature" do
      expect(File).to receive(:read).with("/proc/version_signature").and_return("Ubuntu 6.8.0-155.155-generic 6.8.12\n")
      expect(kgs.version_signature).to eq("Ubuntu 6.8.0-155.155-generic 6.8.12")
    end

    it "is nil on a kernel without one" do
      expect(File).to receive(:read).with("/proc/version_signature").and_raise(Errno::ENOENT)
      expect(kgs.version_signature).to be_nil
    end
  end

  describe "#kernel_fixed?" do
    {
      "6.12.117+deb13-amd64" => false,
      "6.12.122+deb13-amd64" => true,
      "6.12.122+deb13-arm64" => true,
      "6.12.130+deb13-cloud-amd64" => true,
      "6.12.90+deb13.1-amd64" => false,
      "6.12.74+deb13+1-arm64" => false,
      "6.12.125+deb13.1-arm64-16k" => true,
      "6.1.195+deb12-amd64" => false,
      "6.1.0-28-amd64" => false,
      "Ubuntu 6.8.0-155.155-generic 6.8.12" => false,
      "Ubuntu 5.15.0-208.218-generic 5.15.193" => false,
      "Ubuntu 7.0.0-48.48-generic 7.0.6" => false,
      "6.8.0-160-generic" => false,
      "7.4.0" => false,
      "linux" => false,
    }.each do |release, fixed|
      it "says #{release} is #{"not " unless fixed}fixed" do
        expect(kgs.kernel_fixed?(release)).to be fixed
      end
    end

    it "uses the first fixed version of an Ubuntu kernel, upload number included" do
      stub_const("#{described_class}::FIXED_UBUNTU", {"6.8.0" => [160, 161]}.freeze)

      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-159.170-generic 6.8.12")).to be false
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-160.160-generic 6.8.12")).to be false
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-160.161-generic 6.8.12")).to be true
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-161.162-generic 6.8.12")).to be true
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-160.160~22.04.1-generic 6.8.12")).to be false
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-160.161~22.04.1-generic 6.8.12")).to be true
      expect(kgs.kernel_fixed?("Ubuntu 6.8.0-161.162-lowlatency 6.8.12")).to be false
      expect(kgs.kernel_fixed?("Ubuntu 7.0.0-60.60-generic 7.0.9")).to be false
      expect(kgs.kernel_fixed?("6.8.0-161-generic")).to be false
    end
  end

  describe "#uninstall" do
    it "stops and removes the unit, detaches, and removes the binary under the lock" do
      expect_lock
      expect(File).to receive(:exist?).with(unit).and_return(true)
      expect(kgs).to receive(:_run_command).with("systemctl disable --now ktls-guard.service") { calls << :stop }
      expect(FileUtils).to receive(:rm_f).with(unit) { calls << :rm_unit }
      expect(kgs).to receive(:_run_command).with("systemctl daemon-reload") { calls << :reload }
      expect(File).to receive(:exist?).with(bin).and_return(true)
      expect(kgs).to receive(:_run_command).with(bin, "detach") { calls << :detach }
      expect(FileUtils).to receive(:rm_rf).with(install_dir) { calls << :rm_dir }

      kgs.uninstall
      expect(calls).to eq([:lock, :stop, :rm_unit, :reload, :detach, :rm_dir])
    end

    it "does nothing but clean up on a host that never had it" do
      expect_lock
      expect(File).to receive(:exist?).with(unit).and_return(false)
      expect(File).to receive(:exist?).with(bin).and_return(false)
      expect(kgs).not_to receive(:_run_command)
      expect(FileUtils).to receive(:rm_rf).with(install_dir)

      kgs.uninstall
    end
  end

  describe "#download_binary" do
    it "verifies the digest, extracts, and marks the binary executable" do
      expect(File).to receive(:exist?).with(bin).and_return(false)
      expect(FileUtils).to receive(:mkdir_p).with(install_dir)
      expect(kgs).to receive(:safe_write_to_file).with(tarball) do |_, &blk|
        expect(kgs).to receive(:curl_file).with(kgs.package_url, "#{tarball}.tmp")
          .and_return(described_class::PACKAGE_SHA256)
        blk.call(instance_double(File, path: "#{tarball}.tmp"))
      end
      expect(kgs).to receive(:safe_write_to_file).with(bin) do |_, &blk|
        expect(kgs).to receive(:_run_command).with("tar -xzOf #{tarball} ktls-guard > #{bin}.tmp")
        expect(FileUtils).to receive(:chmod).with("a+x", "#{bin}.tmp")
        blk.call(instance_double(File, path: "#{bin}.tmp"))
      end
      expect(FileUtils).to receive(:rm_f).with(tarball)

      kgs.download_binary
    end

    it "fails when the digest does not match" do
      expect(File).to receive(:exist?).with(bin).and_return(false)
      expect(FileUtils).to receive(:mkdir_p).with(install_dir)
      expect(kgs).to receive(:safe_write_to_file).with(tarball) do |_, &blk|
        expect(kgs).to receive(:curl_file).and_return("deadbeef")
        blk.call(instance_double(File, path: "#{tarball}.tmp"))
      end

      expect { kgs.download_binary }.to raise_error(/Invalid SHA-256 digest/)
    end

    it "does not download when the binary is already present" do
      expect(File).to receive(:exist?).with(bin).and_return(true)
      expect(kgs).not_to receive(:safe_write_to_file)

      kgs.download_binary
    end
  end

  describe "PACKAGE_SHA256" do
    it "is a sha256 digest for the host architecture" do
      expect(described_class::PACKAGE_SHA256).to match(/\A[0-9a-f]{64}\z/)
    end
  end

  describe "#package_url" do
    it "names the release asset for the host architecture" do
      arch = Arch.render(x64: "x86_64", arm64: "arm64")
      expect(kgs.package_url).to eq(
        "https://github.com/ubicloud/ktls-guard/releases/download/v#{described_class::VERSION}/" \
        "ktls-guard_Linux_#{arch}.tar.gz",
      )
    end
  end

  describe "#write_unit" do
    it "writes a unit that applies at boot and detaches on stop" do
      expect(kgs).to receive(:safe_write_to_file).with(unit, <<UNIT)
[Unit]
Description=Refuse kernel TLS to local processes (CVE-2026-145930)
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=2min
ExecStart=#{bin} apply
ExecStop=#{bin} detach

[Install]
WantedBy=sysinit.target
UNIT

      kgs.write_unit
    end
  end
end

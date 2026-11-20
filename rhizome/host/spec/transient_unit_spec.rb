# frozen_string_literal: true

require_relative "../lib/transient_unit"

RSpec.describe TransientUnit do
  let(:text) {
    <<~UNIT
      [Unit]
      Description=An ember
      After=network.target

      [Service]
      Slice=ember.slice
      CPUQuota=50%
      Environment=RUST_LOG=info
      ExecStart=/bin/cloud-hypervisor -v --restore "source_url=file:///x y"
      IPAddressDeny=

      [Install]
      WantedBy=multi-user.target
    UNIT
  }

  it "turns a unit's settings into systemd-run properties and its ExecStart into the command" do
    expect(described_class.parse(text)).to eq(["An ember",
      ["After=network.target", "Slice=ember.slice", "CPUQuota=50%", "Environment=RUST_LOG=info", "IPAddressDeny="],
      ["/bin/cloud-hypervisor", "-v", "--restore", "source_url=file:///x y"]])
  end

  it "starts the unit without reloading systemd, clearing an earlier failure first" do
    expect(File).to receive(:exist?).with("/etc/systemd/system/x.service").and_return(false)
    expect(described_class).to receive(:r).with("systemctl", "reset-failed", "x.service").and_raise(CommandFail.new("not loaded", "", ""))
    expect(described_class).to receive(:r).with("systemd-run", "--quiet", "--unit=x.service", "--description=An ember",
      "-p", "After=network.target", "-p", "Slice=ember.slice", "-p", "CPUQuota=50%", "-p", "Environment=RUST_LOG=info", "-p", "IPAddressDeny=",
      "/bin/cloud-hypervisor", "-v", "--restore", "source_url=file:///x y")
    described_class.start("x.service", text)
  end

  it "retires a unit file written the old way, once" do
    expect(File).to receive(:exist?).with("/etc/systemd/system/x.service").and_return(true)
    expect(File).to receive(:delete).with("/etc/systemd/system/x.service")
    expect(described_class).to receive(:r).with("systemctl", "daemon-reload")
    expect(described_class).to receive(:r).with("systemctl", "reset-failed", "x.service")
    expect(described_class).to receive(:r).with("systemd-run", any_args)
    described_class.start("x.service", text)
  end
end

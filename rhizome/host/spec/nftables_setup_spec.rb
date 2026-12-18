# frozen_string_literal: true

require_relative "../lib/nftables_setup"
require "tmpdir"

RSpec.describe NftablesSetup do
  let(:dir) { Dir.mktmpdir }
  let(:conf_dir) { File.join(dir, "nftables.d") }
  let(:nftables_conf) { File.join(dir, "nftables.conf") }

  before do
    stub_const("NftablesSetup::CONF_DIR", conf_dir)
    stub_const("NftablesSetup::NFTABLES_CONF", nftables_conf)
  end

  after { FileUtils.rm_rf(dir) }

  def ruleset(allowed, blocked)
    <<~NFTABLES
      #!/usr/sbin/nft -f
      table inet drop_unused_ip_packets;
      delete table inet drop_unused_ip_packets;
      table inet drop_unused_ip_packets {
        set allowed_ipv4_addresses {
          type ipv4_addr;
      #{allowed}
        }

        set blocked_ipv4_addresses {
          type ipv4_addr;
          flags interval;
      #{blocked}
        }

        chain prerouting {
          type filter hook prerouting priority 0; policy accept;
          ip daddr @allowed_ipv4_addresses accept
          ip daddr @blocked_ipv4_addresses drop
        }

        chain forward {
          type filter hook forward priority 0; policy accept;
          iifname "vetho*" ip daddr { 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24, 198.18.0.0/15, 240.0.0.0/4 } counter drop
          iifname "vetho*" ip6 daddr { 2001:db8::/32, 3fff::/20 } counter drop
        }
      }
    NFTABLES
  end

  # The files are checked when nftables loads them.
  def expect_nftables_loaded(setup, ruleset, nftables_conf_content)
    expect(setup).to receive(:_run_command).with("systemctl enable nftables").ordered
    expect(setup).to receive(:_run_command).with("systemctl reload-or-restart nftables").ordered do
      expect(File.read(File.join(conf_dir, "0.conf"))).to eq(ruleset)
      expect(File.read(nftables_conf)).to eq(nftables_conf_content)
    end
  end

  describe "#initialize" do
    it "rejects a missing argument" do
      expect { described_class.new(["[]"]) }.to raise_error RuntimeError, "expected two arguments, the blocked IPv4 ranges and the host IPv4 addresses as JSON arrays, got 1"
    end
  end

  describe "#run" do
    it "writes both sets and adds the include before nftables loads them" do
      File.write(nftables_conf, "flush ruleset\n")
      setup = described_class.new(['["123.123.123.0/24","146.94.217.0/28"]', '["146.94.217.2"]'])
      expect_nftables_loaded(setup, ruleset("elements = {146.94.217.2}", "elements = {123.123.123.0/24,146.94.217.0/28}"), "flush ruleset\ninclude \"/etc/nftables.d/*.conf\"\n")

      setup.run
    end

    it "writes empty sets and keeps an existing include" do
      File.write(nftables_conf, "flush ruleset\ninclude \"/etc/nftables.d/*.conf\"\n")
      setup = described_class.new(["[]", "[]"])
      expect_nftables_loaded(setup, ruleset("", ""), "flush ruleset\ninclude \"/etc/nftables.d/*.conf\"\n")

      setup.run
    end
  end
end

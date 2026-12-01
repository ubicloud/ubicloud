# frozen_string_literal: true

require_relative "../lib/slot"

RSpec.describe Slot do
  subject(:slot) { described_class.new(2, ip6_block: "2a01:4f8:120:9208:2::/79") }

  it "derives every per-slot name from the index" do
    expect(slot.name).to eq("emslot0002")
    expect(slot.netns).to eq("emslot0002")
    expect(slot.dir).to eq("/vm/emslot0002")
    expect(slot.uid).to eq(60_002)
    expect(slot.veth_host).to eq("emo2")
    expect(slot.veth_ns).to eq("emi2")
    expect(slot.link_host_ip6).to eq("fd00:b1c:ffff:2::1")
    expect(slot.link_ns_ip6).to eq("fd00:b1c:ffff:2::2")
  end

  it "offsets slot addresses past the network and gateway addresses" do
    expect(described_class.slot_address("2a01:4f8:120:9208:2::/79", 0)).to eq("2a01:4f8:120:9208:2::2")
    expect(slot.public_ip6).to eq("2a01:4f8:120:9208:2::4")
  end

  it "has no address when it was built without a block, for operations that do not need one" do
    expect(described_class.new(2).public_ip6).to be_nil
  end

  describe "#exists?" do
    it "is whether the namespace is there" do
      expect(File).to receive(:exist?).with("/var/run/netns/emslot0002").and_return(true)
      expect(slot).to exist
    end
  end

  describe "#ready?" do
    it "is whether a create for this address finished since the last reboot" do
      expect(File).to receive(:read).with("/run/ember/emslot0002").and_return("2a01:4f8:120:9208:2::4")
      expect(slot).to be_ready
    end

    it "is not when the slot was built for another address" do
      expect(File).to receive(:read).with("/run/ember/emslot0002").and_return("2a01:4f8:120:9208:4::4")
      expect(slot).not_to be_ready
    end

    it "is not when no create finished" do
      expect(File).to receive(:read).with("/run/ember/emslot0002").and_raise(Errno::ENOENT)
      expect(slot).not_to be_ready
    end
  end

  describe "#create_user" do
    let(:user) { Etc::Passwd.new("emslot0002", "x", 60_002, 1234) }

    it "creates the slot user with its own group, in the kvm and ember groups" do
      expect(Etc).to receive(:getpwnam).with("emslot0002").and_raise(ArgumentError)
      expect(slot).to receive(:r).with("useradd", "--uid", "60002", "--user-group", "--no-create-home",
        "--home-dir", slot.dir, "--shell", "/usr/sbin/nologin", "--groups", "kvm,ember", "emslot0002")
      slot.create_user
    end

    it "makes sure an existing slot user is in the kvm and ember groups" do
      expect(Etc).to receive(:getpwnam).with("emslot0002").and_return(user)
      expect(Etc).to receive(:getgrgid).with(1234).and_return(Etc::Group.new("emslot0002"))
      expect(slot).to receive(:r).with("usermod", "--append", "--groups", "kvm,ember", "emslot0002")
      slot.create_user
    end

    it "refuses an existing user with another uid, as the tap belongs to the slot's uid" do
      user.uid = 1001
      expect(Etc).to receive(:getpwnam).with("emslot0002").and_return(user)
      expect(slot).not_to receive(:r)
      expect { slot.create_user }.to raise_error(RuntimeError, "emslot0002 has uid 1001, not 60002")
    end

    it "refuses an existing user whose primary group is not its own" do
      expect(Etc).to receive(:getpwnam).with("emslot0002").and_return(user)
      expect(Etc).to receive(:getgrgid).with(1234).and_return(Etc::Group.new("users"))
      expect(slot).not_to receive(:r)
      expect { slot.create_user }.to raise_error(RuntimeError, "emslot0002 is not in its own group")
    end
  end

  describe "#create" do
    it "builds the namespace, the links and the tap, firewalls and routes the slot address, and marks the slot ready" do
      expect(FileUtils).to receive(:rm_f).with("/run/ember/emslot0002").ordered
      expect(slot).to receive(:create_user).ordered
      expect(slot).to receive(:destroy_network).ordered
      [
        [:r, "ip", "netns", "add", "emslot0002"],
        [:r, "ip", "link", "add", "emo2", "type", "veth", "peer", "name", "emi2"],
        [:r, "ip", "link", "set", "emi2", "netns", "emslot0002"],
        [:r, "ip", "addr", "add", "fd00:b1c:ffff:2::1/64", "dev", "emo2", "nodad"],
        [:r, "ip", "link", "set", "emo2", "up"],
        [:ns, "ip", "link", "set", "lo", "up"],
        [:ns, "sysctl", "-q", "-w", "net.ipv6.conf.all.forwarding=1"],
        [:ns, "sysctl", "-q", "-w", "net.ipv6.conf.all.accept_ra=0"],
        [:ns, "ip", "addr", "add", "fd00:b1c:ffff:2::2/64", "dev", "emi2", "nodad"],
        [:ns, "ip", "link", "set", "emi2", "up"],
        [:ns, "ip", "tuntap", "add", "dev", "cltap", "mode", "tap", "user", "60002"],
      ].each { |method, *args| expect(slot).to receive(method).with(*args).ordered }
      expect(CsumGuardSetup).to receive(:maybe_attach_vm).with("emslot0002", ["cltap"]).ordered
      [
        [:ns, "ip", "addr", "add", "fd00:b1c:5b0c::1/64", "dev", "cltap", "nodad"],
        [:ns, "ip", "addr", "add", "10.255.255.1/30", "dev", "cltap"],
        [:ns, "ip", "link", "set", "cltap", "up"],
        [:ns, "ip", "-6", "route", "add", "default", "via", "fd00:b1c:ffff:2::1", "dev", "emi2"],
      ].each { |method, *args| expect(slot).to receive(method).with(*args).ordered }
      expect(slot).to receive(:apply_nftables).with([]).ordered
      expect(slot).to receive(:r).with("ip", "-6", "route", "replace", "2a01:4f8:120:9208:2::4/128", "via", "fd00:b1c:ffff:2::2", "dev", "emo2").ordered
      expect(FileUtils).to receive(:mkdir_p).with("/vm/emslot0002").ordered
      expect(FileUtils).to receive(:chown).with("emslot0002", "emslot0002", "/vm/emslot0002").ordered
      expect(File).to receive(:chmod).with(0o700, "/vm/emslot0002").ordered
      expect(FileUtils).to receive(:mkdir_p).with("/run/ember").ordered
      expect(File).to receive(:write).with("/run/ember/emslot0002", "2a01:4f8:120:9208:2::4").ordered
      slot.create
    end
  end

  describe "#apply_nftables" do
    def ruleset_for(sources)
      written = nil
      expect(slot).to receive(:r)
        .with("ip", "netns", "exec", "emslot0002", "nft", "-f", "-", stdin: anything) { |*, stdin:|
          written = stdin
        }
      slot.apply_nftables(sources)
      written.gsub(/^ +/, "")
    end

    it "lets new TCP connections reach the guest only from the ingress sources and the host's end of the veth" do
      expect(ruleset_for(["2a01:4f8:10a:1:2::/80"])).to include(<<~NFT)
        chain forward { type filter hook forward priority filter; policy drop;
        ct state established,related accept
        iifname "emi2" oifname "cltap" ip6 saddr @ingress_v6 ip6 daddr #{EmberConfig::GUEST_IP6} meta l4proto tcp ct state new accept
        iifname "emi2" oifname "cltap" ip6 saddr fd00:b1c:ffff:2::1 ip6 daddr #{EmberConfig::GUEST_IP6} meta l4proto tcp ct state new accept
        iifname "cltap" drop
        }
      NFT
    end

    it "fills the ingress set and sends the slot address to the guest" do
      ruleset = ruleset_for(["2a01:4f8:10a:1:2::/80"])
      expect(ruleset).to include("elements = { 2a01:4f8:10a:1:2::/80 }")
      expect(ruleset).to include(<<~NFT)
        chain prerouting { type nat hook prerouting priority dstnat; policy accept;
        ip6 daddr 2a01:4f8:120:9208:2::4 dnat ip6 to #{EmberConfig::GUEST_IP6}
        }
      NFT
    end

    it "drops traffic that pretends to be the guest" do
      expect(ruleset_for([])).to include(<<~NFT)
        chain raw_pre { type filter hook prerouting priority raw; policy accept;
        iifname "cltap" ether saddr != #{EmberConfig::GUEST_MAC} drop
        iifname "cltap" ip6 saddr != #{EmberConfig::GUEST_IP6} ip6 saddr != fe80::/64 drop
        }
      NFT
    end

    it "lets only neighbor discovery, loopback and the host's veth reach the namespace itself" do
      expect(ruleset_for([])).to include(<<~NFT)
        chain input { type filter hook input priority filter; policy drop;
        ct state established,related accept
        icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit, nd-router-advert } accept
        iifname "lo" accept
        iifname "emi2" accept
        }
      NFT
    end

    it "writes an empty set when no ingress source is known yet" do
      expect(ruleset_for([])).not_to include("elements =")
    end

    it "lets a failure from nft out, with its own diagnostics" do
      expect(slot).to receive(:r).and_raise(CommandFail.new("nft: syntax error", "", ""))
      expect { slot.apply_nftables([]) }.to raise_error(CommandFail, /syntax error/)
    end
  end

  describe "#destroy_network" do
    it "removes the host-side link, then the namespace" do
      expect(File).to receive(:exist?).with("/sys/class/net/emo2").and_return(true)
      expect(slot).to receive(:r).with("ip", "link", "del", "emo2").ordered
      expect(slot).to receive(:exists?).and_return(true)
      expect(slot).to receive(:r).with("ip", "netns", "del", "emslot0002").ordered
      slot.destroy_network
    end

    it "removes only what is left" do
      expect(File).to receive(:exist?).with("/sys/class/net/emo2").and_return(true)
      expect(slot).to receive(:r).with("ip", "link", "del", "emo2")
      expect(slot).to receive(:exists?).and_return(false)
      slot.destroy_network
    end

    it "does nothing for a slot that has no network" do
      expect(File).to receive(:exist?).with("/sys/class/net/emo2").and_return(false)
      expect(slot).to receive(:exists?).and_return(false)
      expect(slot).not_to receive(:r)
      slot.destroy_network
    end

    it "lets a failure to delete the namespace out" do
      expect(File).to receive(:exist?).with("/sys/class/net/emo2").and_return(false)
      expect(slot).to receive(:exists?).and_return(true)
      expect(slot).to receive(:r).with("ip", "netns", "del", "emslot0002").and_raise(CommandFail.new("busy", "", ""))
      expect { slot.destroy_network }.to raise_error(CommandFail, /busy/)
    end
  end
end

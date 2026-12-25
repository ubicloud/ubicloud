# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe VmHostEmber do
  let(:host) { create_ember_host(vm_host: create_vm_host(net6: "fd00:1::/64", ip6: "fd00:1:2::2")) }
  let(:ember) { host.ember }

  it "is there only on a host brought up to run embers" do
    expect(ember.vm_host).to eq(host)
    expect(create_vm_host.ember).to be_nil
  end

  describe "#ip6_block" do
    it "takes the first /79 of the host's network when the host's address is elsewhere" do
      expect(ember.ip6_block.to_s).to eq("fd00:1::/79")
    end

    it "takes the next one when the first holds the host's address" do
      host.update(ip6: "fd00:1::2")
      expect(ember.ip6_block.to_s).to eq("fd00:1::2:0:0:0/79")
    end

    it "is nil on a host without an IPv6 network of at least a /64" do
      host.update(net6: "fd00:1::/112")
      expect(ember.ip6_block).to be_nil
      host.update(net6: nil)
      expect(ember.ip6_block).to be_nil
    end
  end

  describe "#max_slots" do
    it "divides the host's memory, less its own share, into slots" do
      host.update(total_mem_gib: 32)
      expect(ember.max_slots).to eq(24 * 1024 / (Config.ember_default_memory_mib + 32))
    end

    it "stops at the configured cap" do
      host.update(total_mem_gib: 1024)
      expect(ember.max_slots).to eq(Config.ember_max_slots)
    end
  end

  it "tells the host what it needs to set itself up" do
    expect(ember.host_config).to eq({"max_slots" => ember.max_slots, "ip6_block" => "fd00:1::/79", "ch_version" => Config.ember_ch_version})
  end

  it "sends what the host needs to know about itself along with a command's payload" do
    expect(host.sshable).to receive(:_cmd).with("sudo host/bin/ember template-status ct1", stdin: {
      "host" => {"max_slots" => ember.max_slots, "ip6_block" => "fd00:1::/79", "ch_version" => Config.ember_ch_version},
      "detail" => true,
    }.to_json).and_return("{}")
    expect(ember.cmd_json("sudo host/bin/ember template-status :template", template: "ct1", stdin: {"detail" => true})).to eq({})
  end
end

# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "cloud_hypervisor"
require_relative "ember_config"
require_relative "slot"
require "fileutils"

class EmberManager
  def initialize(max_slots:, ip6_block:, ch_version:)
    @max_slots = max_slots
    @ip6_block = ip6_block
    @ch_version = ch_version
  end

  def setup
    fail "cloud-hypervisor #{@ch_version} is not installed" unless CloudHypervisor::Version.new(@ch_version).downloaded?

    FileUtils.mkdir_p([EmberConfig::VM_ROOT, EmberConfig::STATE_DIR])

    r("sysctl", "-q", "-w", "net.ipv6.conf.all.forwarding=1")
    r("sysctl", "-q", "-w", "vm.unprivileged_userfaultfd=1")

    safe_write_to_file("/etc/systemd/system/ember.slice", <<~SLICE)
      [Unit]
      Description=Embers
      Before=slices.target

      [Slice]
      CPUAccounting=true
      MemoryAccounting=true
    SLICE
    r("systemctl", "daemon-reload")

    created = (0...@max_slots).map { |index| Slot.new(index, ip6_block: @ip6_block) }.reject(&:ready?).each(&:create).count
    {"slots" => @max_slots, "created" => created}
  end
end

# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "cloud_hypervisor"
require_relative "ember_config"
require_relative "slot"
require "etc"
require "fileutils"

class EmberManager
  def initialize(max_slots:, ip6_block:, ch_version:)
    @max_slots = max_slots
    @ip6_block = ip6_block
    @ch_version = ch_version
  end

  def setup
    fail "cloud-hypervisor #{@ch_version} is not installed" unless CloudHypervisor::Version.new(@ch_version).downloaded?
    fail "/dev/userfaultfd is missing; embers need kernel 6.1 or later" unless File.exist?("/dev/userfaultfd")

    FileUtils.mkdir_p([EmberConfig::VM_ROOT, EmberConfig::STATE_DIR])
    File.open(File.join(EmberConfig::STATE_DIR, "setup.lock"), File::RDWR | File::CREAT) do |lock|
      lock.flock(File::LOCK_EX)
      setup_locked
    end
  end

  def setup_locked
    r("sysctl", "-q", "-w", "net.ipv6.conf.all.forwarding=1")
    restrict_userfaultfd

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

  def restrict_userfaultfd
    r("groupadd", "--force", "--system", EmberConfig::GROUP)
    safe_write_to_file("/etc/udev/rules.d/90-ember-userfaultfd.rules", %(KERNEL=="userfaultfd", GROUP="#{EmberConfig::GROUP}", MODE="0660"\n))
    r("udevadm", "control", "--reload")
    r("udevadm", "trigger", "--name-match=userfaultfd")
    r("udevadm", "settle")
    r("sysctl", "-q", "-w", "vm.unprivileged_userfaultfd=0")

    uffd = File.stat("/dev/userfaultfd")
    unless uffd.gid == Etc.getgrnam(EmberConfig::GROUP).gid && uffd.mode & 0o777 == 0o660
      fail "/dev/userfaultfd is not group #{EmberConfig::GROUP} with mode 0660"
    end
  end
end

# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "cloud_hypervisor"
require_relative "ember_config"
require_relative "slot"
require_relative "ember_vm"
require "etc"
require "fileutils"
require "json"

class EmberManager
  def self.for_template_build(template_id)
    new(**JSON.parse(File.read(template_payload_file(template_id))).fetch("host").transform_keys(&:to_sym))
  end

  def self.template_payload_file(template_id)
    File.join(EmberConfig::STATE_DIR, "template-#{EmberConfig.check_name(template_id)}-payload.json")
  end

  def initialize(max_slots:, ip6_block:, ch_version:)
    @max_slots = max_slots
    @ip6_block = ip6_block
    @ch_version = ch_version
  end

  def setup
    fail "cloud-hypervisor #{@ch_version} is not installed" unless CloudHypervisor::Version.new(@ch_version).downloaded?
    fail "/dev/userfaultfd is missing; embers need kernel 6.1 or later" unless File.exist?("/dev/userfaultfd")

    FileUtils.mkdir_p([EmberConfig::VM_ROOT, EmberConfig::STATE_DIR, EmberConfig::TEMPLATE_ROOT])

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

  # The data image is not attached to the build, but a copy is only of use
  # on a host that also has it, to back new embers' volumes.
  def build_template(template_id, root_image:, data_image:, memory_mib:, vcpus:, ch_version:)
    state = read_template_state(template_id)
    return state if state["state"] == "ready" || template_build_running?(template_id)

    missing = [root_image, data_image].reject { |image| File.exist?(image_path(image)) }
    unless missing.empty?
      return write_template_state(template_id, {"state" => "failed", "detail" => "missing images: #{missing.join(", ")}"})
    end

    write_template_state(template_id, {"state" => "building"})
    safe_write_to_file(self.class.template_payload_file(template_id), JSON.generate({
      root_image: root_image, memory_mib: memory_mib, vcpus: vcpus, ch_version: ch_version,
      host: {max_slots: @max_slots, ip6_block: @ip6_block, ch_version: @ch_version},
    }))
    r("systemd-run", "--unit", "ember-template-#{template_id}", "--collect", "--quiet",
      "--working-directory", File.expand_path("../..", __dir__),
      File.expand_path("../bin/ember", __dir__), "run-template-build", template_id)
    {"state" => "building"}
  end

  # Builds share the one build slot, so they take turns.
  def run_template_build(template_id)
    params = JSON.parse(File.read(self.class.template_payload_file(template_id)), symbolize_names: true)
    File.open(File.join(EmberConfig::STATE_DIR, "template-build.lock"), File::RDWR | File::CREAT) do |lock|
      lock.flock(File::LOCK_EX)
      build_template_snapshot(template_id, **params.except(:host))
    end
    write_template_state(template_id, {"state" => "ready"})
  rescue => e
    warn "template build #{template_id} failed: #{e.message}"
    write_template_state(template_id, {"state" => "failed", "detail" => e.message})
  ensure
    FileUtils.rm_f(self.class.template_payload_file(template_id))
  end

  # A build that stopped without recording how it went, because the host
  # rebooted or the unit was killed, failed. The unit is checked before the
  # state is read, so a build that finishes in between is not mistaken for
  # one that died.
  def template_status(template_id)
    running = template_build_running?(template_id)
    state = read_template_state(template_id)
    return state if running || state["state"] != "building"
    {"state" => "failed", "detail" => "the build stopped without finishing"}
  end

  def delete_template(template_id)
    EmberConfig.check_name(template_id)
    r("systemctl", "stop", "ember-template-#{template_id}.service") if template_build_running?(template_id)
    dir = EmberConfig.template_dir(template_id)
    FileUtils.rm_r(dir) if File.exist?(dir)
    [template_state_file(template_id), self.class.template_payload_file(template_id)].each do |file|
      File.unlink(file)
    rescue Errno::ENOENT
      nil
    end
    {"deleted" => true}
  end

  private

  def template_state_file(template_id)
    File.join(EmberConfig::STATE_DIR, "template-#{EmberConfig.check_name(template_id)}.json")
  end

  def write_template_state(template_id, state)
    FileUtils.mkdir_p(EmberConfig::STATE_DIR)
    safe_write_to_file(template_state_file(template_id), JSON.generate(state))
    state
  end

  def read_template_state(template_id)
    path = template_state_file(template_id)
    File.exist?(path) ? JSON.parse(File.read(path)) : {"state" => "absent"}
  end

  def image_path(name)
    File.join(EmberConfig::IMAGE_ROOT, "#{EmberConfig.check_name(name)}.raw")
  end

  def template_build_running?(template_id)
    r("systemctl", "is-active", "--quiet", "ember-template-#{template_id}.service")
    true
  rescue CommandFail
    false
  end

  # One slot past the ones embers use, so a build never takes an ember's.
  def build_slot
    Slot.new(@max_slots, ip6_block: @ip6_block)
  end

  def build_template_snapshot(template_id, root_image:, memory_mib:, vcpus:, ch_version:)
    slot = build_slot
    slot.create unless slot.ready?
    vm = EmberVm.new(slot, ch_version: ch_version)
    dir = EmberConfig.template_dir(template_id)
    FileUtils.rm_rf(dir)

    begin
      # A build killed before it could clean up leaves its VM in the slot.
      vm.shutdown
      vm.boot(root_image: image_path(root_image), memory_mib: memory_mib, vcpus: vcpus)
      vm.wait_serial("CELL-TEMPLATE-READY", timeout: 300)
      # The unit that printed the marker exits right after it, and a clone
      # should not wake up with it still running.
      sleep 2
      vm.pause_vm
      vm.snapshot
    ensure
      vm.shutdown
    end
    vm.save_snapshot(dir)
  end
end

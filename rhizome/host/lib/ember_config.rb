# frozen_string_literal: true

module EmberConfig
  GUEST_MAC = "02:5b:0c:00:00:02"
  GUEST_IP6 = "fd00:b1c:5b0c::2"
  GUEST_ROUTER_IP6 = "fd00:b1c:5b0c::1"
  GUEST_ROUTER_IP4 = "10.255.255.1"

  VM_ROOT = "/vm"
  TEMPLATE_ROOT = "/var/storage/ember/templates"
  IMAGE_ROOT = "/var/storage/images"
  STATE_DIR = "/var/lib/ember"
  RUN_DIR = "/run/ember"
  GROUP = "ember"

  # Template ids and image names end up in paths and in cloud-hypervisor's
  # arguments.
  def self.check_name(name)
    fail "bad name #{name.inspect}" unless name.is_a?(String) && name.match?(/\A[a-z0-9][a-z0-9.-]*\z/)
    name
  end

  def self.slot_name(index)
    format("emslot%04d", index)
  end

  def self.slot_dir(index)
    File.join(VM_ROOT, slot_name(index))
  end

  def self.template_dir(template_id)
    File.join(TEMPLATE_ROOT, check_name(template_id))
  end
end

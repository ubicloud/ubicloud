# frozen_string_literal: true

require_relative "../../common/lib/util"
require "fileutils"

# GRO on the namespace end of a VM's veth pair lets private traffic reach
# the VM's tap in large frames. MARKER is the switch, and it sits in /etc
# so it survives a reboot. VmSetup calls maybe_enable_vm after it creates
# a pair, so a rebuilt veth gets GRO back without a boot unit. VMs are
# listed by their vetho end, which only names them and is never changed.
class VethGroSetup
  MARKER = "/etc/ubicloud-veth-gro"
  LOCK_PATH = "/run/lock/veth-gro.lock"

  def self.maybe_enable_vm(vm_name)
    new.maybe_enable_vm(vm_name)
  end

  def install
    install_ethtool
    with_lock do
      created = !File.exist?(MARKER)
      FileUtils.touch(MARKER)
      begin
        each_vm { |vm_name| set_gro(vm_name, "on") }
      rescue CommandFail
        FileUtils.rm_f(MARKER) if created
        raise
      end
    end
  end

  def uninstall
    with_lock do
      FileUtils.rm_f(MARKER)
      each_vm { |vm_name| set_gro(vm_name, "off") }
    end
  end

  def maybe_enable_vm(vm_name)
    return unless File.exist?(MARKER)

    set_gro(vm_name, "on")
  end

  def install_ethtool
    r "ethtool", "--version"
  rescue Errno::ENOENT
    r "env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "-y", "install", "ethtool"
  end

  def with_lock
    File.open(LOCK_PATH, File::RDWR | File::CREAT) do |f|
      f.flock(File::LOCK_EX)
      yield
    end
  end

  def each_vm
    Dir.glob("/sys/class/net/vetho*").each do |path|
      vm_name = File.basename(path).delete_prefix("vetho")
      begin
        yield vm_name
      rescue CommandFail
        raise unless veth_gone?(vm_name)
      end
    end
  end

  def veth_gone?(vm_name)
    r("ip", "-n", vm_name, "link", "show", "dev", "vethi#{vm_name}", expect: [0, 1, 255]).empty?
  end

  def set_gro(vm_name, state)
    r "ip", "netns", "exec", vm_name, "ethtool", "-K", "vethi#{vm_name}", "gro", state
  end
end

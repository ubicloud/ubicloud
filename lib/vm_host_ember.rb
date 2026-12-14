# frozen_string_literal: true

class VmHostEmber
  attr_reader :vm_host

  def initialize(vm_host)
    @vm_host = vm_host
  end

  def ip6_block
    return unless (net6 = vm_host.net6) && net6.netmask.prefix_len <= 64
    first = net6.resize(79)
    (vm_host.ip6 && first.contains(vm_host.ip6)) ? first.next_sib : first
  end

  # 8 GiB for the host, and ~30 MiB per slot for its cloud-hypervisor and
  # ubiblk processes.
  def max_slots
    [(vm_host.total_mem_gib - 8) * 1024 / (Config.ember_default_memory_mib + 32), Config.ember_max_slots].min
  end

  # Runs a host/bin/ember command. What the host needs to know about itself
  # travels with every call rather than living in a file on the host, the way
  # a VM's settings reach setup-vm.
  def cmd_json(command, stdin: {}, **)
    vm_host.sshable.cmd_json(command, stdin: {"host" => host_config}.merge(stdin).to_json, **)
  end

  def host_config
    {"max_slots" => max_slots, "ip6_block" => ip6_block.to_s, "ch_version" => Config.ember_ch_version}
  end
end

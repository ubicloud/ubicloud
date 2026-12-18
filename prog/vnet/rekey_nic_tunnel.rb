# frozen_string_literal: true

class Prog::Vnet::RekeyNicTunnel < Prog::Base
  subject_is :nic

  def before_run
    if nic.destroy_set?
      pop "nic.destroy semaphore is set"
    end

    vm = nic.vm
    vm_host = vm&.vm_host
    if !vm || vm.display_state == "deleting" ||
        (VmHost::DOWN_STRAND_LABELS.include?(vm_host.strand.label) && !vm_host.sshable.available?)
      pop "nic cannot take part in rekey"
    end
  end

  label def setup_inbound
    nic.dst_ipsec_tunnels(eager: {src_nic: :vm, dst_nic: :vm}).each do |tunnel|
      args = tunnel.src_nic.rekey_payload
      next unless args

      policy = Xfrm.new(nic, tunnel, "fwd")
      policy.create_state
      policy.upsert_policy
    end

    pop "inbound_setup is complete"
  end

  label def setup_outbound
    nic.src_ipsec_tunnels(eager: {src_nic: :vm, dst_nic: :vm}).each do |tunnel|
      args = tunnel.src_nic.rekey_payload
      next unless args
      next unless tunnel.dst_nic.vm&.ephemeral_net6

      policy = Xfrm.new(nic, tunnel, "out")
      # A peer outside this pass can only decrypt the SA its existing policy uses
      next if !tunnel.dst_nic.rekey_payload && policy.exists?

      policy.create_state
      policy.upsert_policy
      policy.create_private_routes
    end

    pop "outbound_setup is complete"
  end

  label def drop_old_state
    src_tunnels = nic.src_ipsec_tunnels(eager: {dst_nic: :vm})
    dst_tunnels = nic.dst_ipsec_tunnels(eager: {src_nic: :vm})
    if src_tunnels.empty? && dst_tunnels.empty?
      flush_all_states
      pop "drop_old_state is complete early"
    end

    new_spis = [nic.rekey_payload["spi4"], nic.rekey_payload["spi6"]]
    new_spis += dst_tunnels.map do |tunnel|
      next unless tunnel.src_nic.rekey_payload

      [tunnel.src_nic.rekey_payload["spi4"], tunnel.src_nic.rekey_payload["spi6"]]
    end.flatten

    vm_name = src_tunnels.first.vm_name(nic)
    state_data = nic.vm.vm_host.sshable.cmd("sudo ip -n :vm_name xfrm state", vm_name:, log: :on_error)

    # Extract SPIs along with src and dst from state data
    states = state_data.scan(/^src (\S+) dst (\S+).*?proto esp spi (0x[0-9a-f]+)/m)

    # Peers outside this pass keep using the states they share with this NIC
    kept_addresses = []
    peers = src_tunnels.map(&:dst_nic) + dst_tunnels.map(&:src_nic)
    peers.each do |peer|
      next if peer.rekey_payload || !peer.vm&.ephemeral_net6

      kept_addresses << Xfrm.tunnel_address(peer.vm).addr
    end

    # Identify which states to drop
    states_to_drop = states.reject do |src, dst, spi|
      new_spis.include?(spi) || kept_addresses.include?(NetAddr.parse_ip(src).addr) || kept_addresses.include?(NetAddr.parse_ip(dst).addr)
    end
    states_to_drop.each do |src, dst, spi|
      nic.vm.vm_host.sshable.cmd("sudo ip -n :vm_name xfrm state delete src :src dst :dst proto esp spi :spi", vm_name:, src:, dst:, spi:)
    end

    pop "drop_old_state is complete"
  end

  # "ip xfrm state deleteall" exits 1 with "State buffer overflow" when the
  # namespace holds more SAs than iproute2's dump buffer. Fall back to deleting
  # the states one by one instead of retrying the same command forever.
  def flush_all_states
    sshable = nic.vm.vm_host.sshable
    vm_name = nic.vm.inhost_name
    sshable.cmd("sudo ip -n :vm_name xfrm state deleteall", vm_name:)
  rescue Sshable::SshError
    state_data = sshable.cmd("sudo ip -n :vm_name xfrm state", vm_name:, log: :on_error)
    state_data.scan(/^src (\S+) dst (\S+).*?proto esp spi (0x[0-9a-f]+)/m).each do |src, dst, spi|
      sshable.cmd("sudo ip -n :vm_name xfrm state delete src :src dst :dst proto esp spi :spi", vm_name:, src:, dst:, spi:)
    end
  end

  class Xfrm
    FORWARD = "fwd"

    def self.tunnel_address(vm)
      net = vm.ephemeral_net6
      halved = net.resize(net.netmask.prefix_len + 1)
      halved.next_sib.network
    end

    def initialize(nic, tunnel, direction)
      @nic = nic
      @tunnel = tunnel
      @namespace = tunnel.vm_name(nic)
      @tmpl_src = Xfrm.tunnel_address(tunnel.src_nic.vm)
      @tmpl_dst = Xfrm.tunnel_address(tunnel.dst_nic.vm)
      @reqid = tunnel.src_nic.rekey_payload["reqid"]
      @dir = direction
      @args = tunnel.src_nic.rekey_payload
    end

    def upsert_policy
      apply_policy(@tunnel.src_nic.private_ipv4, @tunnel.dst_nic.private_ipv4)
      apply_policy(@tunnel.src_nic.private_ipv6, @tunnel.dst_nic.private_ipv6)
    end

    def exists?
      policy_exists?(@tunnel.src_nic.private_ipv4, @tunnel.dst_nic.private_ipv4) &&
        policy_exists?(@tunnel.src_nic.private_ipv6, @tunnel.dst_nic.private_ipv6)
    end

    def create_state
      create_xfrm_state(@tmpl_src, @tmpl_dst, @args["spi4"], true)
      create_xfrm_state(@tmpl_src, @tmpl_dst, @args["spi6"], false)
    end

    def create_private_routes
      [@tunnel.dst_nic.private_ipv6, @tunnel.dst_nic.private_ipv4].each do |dst_ip|
        @nic.vm.vm_host.sshable.cmd("sudo ip -n :namespace route replace :dst_ip dev vethi:namespace", namespace: @namespace, dst_ip:)
      end
    end

    private

    def apply_policy(src, dst)
      cmd = policy_exists?(src, dst) ? "update" : "add"
      return if cmd == "update" && @dir == FORWARD

      cmd, kw = form_command(src, dst, cmd)
      @nic.vm.vm_host.sshable.cmd(cmd, **kw)
    end

    def create_xfrm_state(src, dst, spi, is_ipv4)
      key = @tunnel.src_nic.encryption_key
      begin
        cmd = "sudo -- xargs -I {} -- ip -n :namespace xfrm state add src :src dst :dst proto esp spi :spi reqid :reqid mode tunnel aead 'rfc4106(gcm(aes))' {} 128"

        cmd = NetSsh.combine(cmd, "flag esn replay-window 4096") if @args["esn"]

        cmd = NetSsh.combine(cmd, "sel src 0.0.0.0/0 dst 0.0.0.0/0") if is_ipv4

        @nic.vm.vm_host.sshable.cmd(cmd, namespace: @namespace, src:, dst:, spi:, reqid: @reqid, stdin: key)
      rescue Sshable::SshError => e
        raise unless e.stderr.include?("File exists")
      end
    end

    def policy_exists?(src, dst)
      cmd, kw = form_command(src, dst, "show")
      !@nic.vm.vm_host.sshable.cmd(cmd, **kw).empty?
    end

    def form_command(src, dst, cmd)
      kw = {namespace: @namespace, cmd:, src:, dst:, dir: @dir}
      base = "sudo ip -n :namespace xfrm policy :cmd src :src dst :dst dir :dir"

      unless cmd == "show"
        kw.merge!(tmpl_src: @tmpl_src, tmpl_dst: @tmpl_dst, req_id: (@dir == FORWARD) ? 0 : @reqid)
        base = NetSsh.combine(base, "tmpl src :tmpl_src dst :tmpl_dst proto esp reqid :req_id mode tunnel")
      end

      [base, kw]
    end
  end
end

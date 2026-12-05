# frozen_string_literal: true

class Prog::SetupPacketLossProbe < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :enable

  label def start
    if enable
      action = "install"
      peer_ids = VmHost.packet_loss_probe_assignments.fetch(vm_host.id, [])
      hosts = Sshable.where(id: peer_ids).select_hash(:id, :host)
      stdin = peer_ids.to_h { |id| [UBID.to_ubid(id), hosts.fetch(id)] }.to_json
    else
      action = "uninstall"
    end

    begin
      sshable.cmd("sudo host/bin/setup-packet-loss-probe :action", action:, stdin:)
    rescue Sshable::SshError => ex
      stderr = ex.stderr.to_s
      stderr = stderr.byteslice(-Util::STDERR_LOG_TAIL..) if stderr.bytesize > Util::STDERR_LOG_TAIL
      stderr = stderr.scrub("")
      Prog::PageNexus.assemble("#{vm_host.ubid} could not #{action} the packet loss probe",
        ["PacketLossProbeFailed", vm_host.id], vm_host.ubid, resource_id: vm_host.id,
        extra_data: {"stderr" => stderr})
      pop "packet loss probe #{action} failed"
    rescue *Sshable::SSH_CONNECTION_ERRORS => ex
      Clog.emit("packet loss probe #{action} skipped because the host is unreachable", {packet_loss_probe_unreachable: {vm_host: vm_host.ubid, action:, error: Util.exception_to_hash(ex)}})
      pop "packet loss probe #{action} skipped, host unreachable"
    end

    vm_host.update(packet_loss_probe_peer_ids: enable ? Sequel.pg_array(peer_ids, :uuid) : nil)
    Page.from_tag_parts("PacketLossProbeFailed", vm_host.id)&.incr_resolve
    pop(enable ? "packet loss probe installed" : "packet loss probe uninstalled")
  end
end

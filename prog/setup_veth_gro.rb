# frozen_string_literal: true

# Install or uninstall veth GRO, and record the outcome in
# vm_host.veth_gro_enabled.
#
# Runs in the host's strand, so failures page rather than raise: a
# retried failure would block the host's other work.
class Prog::SetupVethGro < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :enable

  label def start
    register_deadline(nil, 10 * 60, message: "finish setting up veth gro")
    action = enable ? "install" : "uninstall"

    begin
      sshable.cmd("sudo host/bin/setup-veth-gro :action", action:)
    rescue Sshable::SshError => ex
      stderr = ex.stderr.to_s
      stderr = stderr.byteslice(-Util::STDERR_LOG_TAIL..) if stderr.bytesize > Util::STDERR_LOG_TAIL
      stderr = stderr.scrub("")
      Prog::PageNexus.assemble("#{vm_host.ubid} could not #{action} veth GRO",
        ["VethGroFailed", vm_host.ubid], vm_host.ubid, resource_id: vm_host.id,
        extra_data: {"stderr" => stderr})
      pop "veth gro #{action} failed"
    end

    vm_host.update(veth_gro_enabled: enable)
    Page.from_tag_parts("VethGroFailed", vm_host.ubid)&.incr_resolve
    pop(enable ? "veth gro installed" : "veth gro uninstalled")
  end
end

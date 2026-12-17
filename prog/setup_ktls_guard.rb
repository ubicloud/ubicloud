# frozen_string_literal: true

# Install or uninstall the kTLS guard, and record the outcome in
# vm_host.ktls_guard.
#
# On a kernel that has the fix, install records that the guard is not
# needed, and leaves any guard for uninstall to remove.
#
# This runs in the host's strand, where a retried failure would block
# other work on the host, so failures page rather than raise.
class Prog::SetupKtlsGuard < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :enable

  # The bits of vm_host.ktls_guard. A host with neither is exposed, and
  # a host with both has a guard left to uninstall.
  INSTALLED = 0b01  # the guard is installed
  NOT_NEEDED = 0b10 # the kernel has the fix

  label def start
    register_deadline(nil, 10 * 60, message: "finish setting up ktls guard")
    action = enable ? "install" : "uninstall"

    begin
      out = sshable.cmd("sudo host/bin/setup-ktls-guard :action", action:)
    rescue Sshable::SshError => ex
      stderr = ex.stderr.to_s
      stderr = stderr.byteslice(-Util::STDERR_LOG_TAIL..) if stderr.bytesize > Util::STDERR_LOG_TAIL
      stderr = stderr.scrub("")
      Prog::PageNexus.assemble("#{vm_host.ubid} could not #{action} the kTLS guard",
        ["KtlsGuardFailed", vm_host.ubid], vm_host.ubid, resource_id: vm_host.id,
        extra_data: {"stderr" => stderr})
      pop "ktls guard #{action} failed"
    end

    Page.from_tag_parts("KtlsGuardFailed", vm_host.ubid)&.incr_resolve
    if enable && out.start_with?("not needed")
      still = out.start_with?("not needed, still installed")
      vm_host.update(ktls_guard: NOT_NEEDED | (still ? INSTALLED : 0))
      pop "ktls guard #{out.strip}"
    end

    # An uninstall keeps NOT_NEEDED, as it does not learn whether the
    # kernel has the fix.
    vm_host.update(ktls_guard: enable ? INSTALLED : vm_host.ktls_guard & NOT_NEEDED)
    pop(enable ? "ktls guard installed" : "ktls guard uninstalled")
  end
end

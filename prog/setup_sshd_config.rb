# frozen_string_literal: true

class Prog::SetupSshdConfig < Prog::Base
  subject_is :sshable
  semaphore :destroy

  label def start
    register_deadline(nil, 10 * 60, message: "configure sshd on #{UBID.to_ubid(sshable.id)}")
    hop_apply_config
  end

  label def apply_config
    sshable.cmd("sudo common/bin/setup-sshd-config")
    hop_verify
  end

  # sshd keeps serving connections opened before the reload, so only a new
  # connection shows that it still accepts the control plane.
  label def verify
    sshable.start_fresh_session { sshable.cmd("true", session: it) }
    pop "configured sshd"
  end
end

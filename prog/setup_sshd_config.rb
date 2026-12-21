# frozen_string_literal: true

class Prog::SetupSshdConfig < Prog::Base
  subject_is :sshable
  semaphore :destroy

  frame_reader :target_folder

  def transaction_around_run?
    false
  end

  # Entry label for a machine whose rhizome may not have the program yet.
  label def install_rhizome
    pop "sshable is gone" unless sshable
    register_deadline(nil, 10 * 60, message: "configure sshd on #{UBID.to_ubid(sshable.id)}")
    hop_push :start, Prog::InstallRhizome, new_frame: {"target_folder" => target_folder}
  end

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
    hop_record_host_keys
  end

  label def record_host_keys
    allow_database_modifications!
    sshable.check_for_new_host_keys
    pop "configured sshd"
  end
end

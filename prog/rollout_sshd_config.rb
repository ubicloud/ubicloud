# frozen_string_literal: true

class Prog::RolloutSshdConfig < Prog::Base
  semaphore :pause, :destroy
  frame_reader :target_folder, :concurrency, :remaining, :completed

  # target_folder: The rhizome folder to reinstall before configuring sshd.
  # sshable_ids: Array of Sshable ids to configure. Duplicate ids are removed.
  # concurrency: The maximum number of machines configured at once.
  # started_by: Who started the rollout.
  #
  # Rhizome is reinstalled from target_folder before the sshd config is applied.
  # A machine that does not finish keeps its slot, so the rollout stops once
  # concurrency machines are stuck.
  def self.assemble(target_folder:, sshable_ids:, concurrency:, started_by: nil)
    fail "concurrency must be a positive integer" unless concurrency.is_a?(Integer) && concurrency.positive?

    sshable_ids = sshable_ids.uniq

    unless Sshable.where(id: sshable_ids).exclude(unix_user: "runneradmin").count == sshable_ids.size
      fail "sshable_ids must be ids of existing sshables other than GitHub runners"
    end

    unless RhizomeInstallation.where(id: sshable_ids).exclude(folder: target_folder).empty?
      fail "sshable_ids include a machine whose rhizome folder is not #{target_folder}"
    end

    Strand.create(
      prog: "RolloutSshdConfig",
      label: "wait",
      stack: [{
        "target_folder" => target_folder,
        "concurrency" => concurrency,
        "remaining" => sshable_ids,
        "completed" => [],
        "started_by" => started_by,
      }],
    )
  end

  label def wait
    reap(fallthrough: true, reaper: ->(child) { completed << child.stack.first["subject_id"] if child.exitval["msg"] == "configured sshd" }) do
      pop "rollout completed" if remaining.empty?
    end
    strand.modified!(:stack)
    nap 60 * 60 if pause_set?
    remaining.shift(concurrency - strand.children_dataset.count).each do
      bud Prog::SetupSshdConfig, {"subject_id" => it, "target_folder" => target_folder}, :install_rhizome
    end
    nap 15
  end

  label def destroy
    Semaphore.incr(strand.children_dataset.select(:id), "destroy")
    reap { pop "rollout cancelled" }
  end
end

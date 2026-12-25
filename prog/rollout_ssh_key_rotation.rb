# frozen_string_literal: true

class Prog::RolloutSshKeyRotation < Prog::Base
  semaphore :pause, :destroy
  frame_reader :concurrency, :remaining, :completed

  # sshable_ids: Array of Sshable ids to rotate. Duplicate ids are removed.
  # concurrency: The maximum number of machines rotated at once.
  # started_by: Who started the rollout.
  #
  # A machine that does not finish keeps its slot, so the rollout stops once
  # concurrency machines are stuck.
  def self.assemble(sshable_ids:, concurrency:, started_by: nil)
    fail "concurrency must be a positive integer" unless concurrency.is_a?(Integer) && concurrency.positive?

    sshable_ids = sshable_ids.uniq

    unless Sshable.where(id: sshable_ids).exclude(unix_user: "runneradmin").count == sshable_ids.size
      fail "sshable_ids must be ids of existing sshables other than GitHub runners"
    end

    Strand.create(
      prog: "RolloutSshKeyRotation",
      label: "wait",
      stack: [{
        "concurrency" => concurrency,
        "remaining" => sshable_ids,
        "completed" => [],
        "started_by" => started_by,
      }],
    )
  end

  label def wait
    reap(fallthrough: true, reaper: ->(child) { completed << child.stack.first["subject_id"] if child.exitval["msg"] == "key rotated successfully" }) do
      pop "rollout completed" if remaining.empty?
    end
    strand.modified!(:stack)
    nap 60 * 60 if pause_set?
    remaining.shift(concurrency - strand.children_dataset.count).each do
      bud Prog::RotateSshKey, {"subject_id" => it}
    end
    nap 15
  end

  label def destroy
    Semaphore.incr(strand.children_dataset.select(:id), "destroy")
    reap { pop "rollout cancelled" }
  end
end

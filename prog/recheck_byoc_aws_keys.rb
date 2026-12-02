# frozen_string_literal: true

require "aws-sdk-core"
require "digest"

class Prog::RecheckByocAwsKeys < Prog::Base
  frame_accessor :last_location_id, :last_run_start, :actions_digest, :renotify

  WAIT_BETWEEN_LOCATIONS = 60
  WAIT_BETWEEN_RUNS = 24 * 60 * 60

  label def start
    self.last_run_start = now
    self.last_location_id = "00000000-0000-0000-0000-000000000000"
    digest = Digest::SHA256.hexdigest(LocationCredentialAws::BYOC_REQUIRED_ACTIONS.join(","))
    self.renotify = (actions_digest != digest)
    self.actions_digest = digest
    hop_check
  end

  label def check
    if (location = next_location)
      self.last_location_id = location.id
      message = begin
        location.location_credential_aws.check_byoc_keys
      rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => e
        Clog.emit("could not re-check BYOC AWS keys", Util.exception_to_hash(e, into: {location_id: location.id}))
        nap WAIT_BETWEEN_LOCATIONS
      end

      # a re-check only warns, it never gates
      changed = location.this.ready.where(Sequel.lit("state_message IS DISTINCT FROM ?", message)).update(state_message: message) == 1
      hop_notify if message && (changed || renotify)
      nap WAIT_BETWEEN_LOCATIONS
    end

    hop_wait
  end

  label def notify
    # the location can be deleted between check and notify
    if (location = Location[last_location_id])
      location.send_byoc_keys_problem_email
    end
    nap_hop(WAIT_BETWEEN_LOCATIONS, :check)
  end

  label def wait
    remaining = last_run_start + WAIT_BETWEEN_RUNS - now
    hop_start if remaining < 0
    nap(remaining + 60)
  end

  private

  def next_location
    Location.where(byoc: true).ready
      .where(Sequel[:id] > last_location_id)
      .where(project_id: Project.where(visible: true).select(:id))
      .order(:id).first
  end

  def now
    Time.now.to_i
  end
end

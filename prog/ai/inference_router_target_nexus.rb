# frozen_string_literal: true

class Prog::Ai::InferenceRouterTargetNexus < Prog::Base
  subject_is :inference_router_target

  def self.assemble(inference_router_id:, inference_router_model_id:, name:, priority:, inflight_limit:, host: "", enabled: false, extra_configs: {}, api_key: SecureRandom.alphanumeric(32))
    DB.transaction do
      target = InferenceRouterTarget.create(
        inference_router_id:,
        inference_router_model_id:,
        name:,
        host:,
        api_key:,
        inflight_limit:,
        priority:,
        extra_configs:,
        enabled:,
      )

      Strand.create_with_id(target, prog: "Ai::InferenceRouterTargetNexus", label: "start")
    end
  end

  label def start
    nap_hop(60 * 60 * 24 * 30, :wait)
  end

  label def wait
    nap 60 * 60 * 24 * 30
  end

  label def destroy
    decr_destroy

    inference_router_target.destroy
    pop "inference router target is deleted"
  end
end

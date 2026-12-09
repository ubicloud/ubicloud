# frozen_string_literal: true

require "spec_helper"
require_relative "../../../prog/ai/inference_router_target_nexus"

RSpec.describe Prog::Ai::InferenceRouterTargetNexus do
  subject(:nexus) { described_class.new(target_strand) }

  let(:project) { Project.create(name: "default") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  let(:inference_router) do
    Prog::Ai::InferenceRouterNexus.assemble(
      project_id: project.id,
      location_id:,
    )
  end

  let(:inference_router_model) do
    InferenceRouterModel.create(
      model_name: "meta-llama/Llama-3.2-1B-Instruct",
      prompt_billing_resource: "llama-3-2-1b-it-input",
      completion_billing_resource: "llama-3-2-1b-it-output",
      project_inflight_limit: 100,
      project_prompt_tps_limit: 10_000,
      project_completion_tps_limit: 10_000,
      visible: true,
      tags: {capability: "Text Generation"},
    )
  end

  let(:target_strand) do
    described_class.assemble(
      inference_router_id: inference_router.id,
      inference_router_model_id: inference_router_model.id,
      name: "target",
      priority: 1,
      inflight_limit: 10,
    )
  end

  before do
    Firewall.create(
      name: "inference-router-firewall",
      project_id: project.id,
      location_id:,
      description: "inference-router-firewall",
    )

    allow(Config).to receive(:inference_endpoint_service_project_id)
      .and_return(project.id)
  end

  describe ".assemble" do
    it "creates an InferenceRouterTarget with expected attributes" do
      strand = described_class.assemble(
        inference_router_id: inference_router.id,
        inference_router_model_id: inference_router_model.id,
        name: "target",
        priority: 1,
        inflight_limit: 10,
      )

      target = strand.subject
      expect(target.inference_router_model_id).to eq(inference_router_model.id)
      expect(target.inference_router_id).to eq(inference_router.id)
    end
  end

  describe "#start" do
    it "hops to wait" do
      expect { nexus.start }.to hop("wait", nap: 60 * 60 * 24 * 30)
    end
  end

  describe "#wait" do
    it "naps for a long time (30 days)" do
      expect { nexus.wait }.to nap(60 * 60 * 24 * 30)
    end
  end

  describe "#destroy" do
    it "destroys target" do
      expect { nexus.destroy }.to exit({"msg" => "inference router target is deleted"})
    end
  end
end

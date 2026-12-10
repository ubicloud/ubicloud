# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe GithubCompletedWorkflowJob do
  let(:job) { described_class.new(duration: 130, completed_at: Time.utc(2026, 9, 1, 10, 2, 30), billed_vm_size: "standard-4") }

  describe "#billed_minutes" do
    it "rounds the duration up to whole minutes" do
      expect(job.billed_minutes).to eq 3

      job.duration = 120
      expect(job.billed_minutes).to eq 2
    end
  end

  describe "#cost" do
    it "uses the billing rate that was active when the job completed" do
      expect(job.cost).to eq 3 * 0.0025

      job.completed_at = Time.utc(2026, 8, 1, 10, 2, 30)
      expect(job.cost).to eq 3 * 0.002
    end
  end
end

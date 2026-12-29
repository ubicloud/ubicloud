# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe BillingUsage do
  let(:project) { Project.create(name: "usage") }
  let(:now) { Time.utc(2026, 11, 15) }
  let(:month_start) { Time.utc(2026, 11) }
  let(:month_end) { Time.utc(2026, 12) }

  def vm_rate
    BillingRate.from_resource_properties("VmVCpu", "standard", "hetzner-fsn1", false, BILLING_RATE_ACTIVE_AT)
  end

  def runner_rate
    BillingRate.from_resource_properties("GitHubRunnerMinutes", "standard-4", "global", false, BILLING_RATE_ACTIVE_AT)
  end

  def create_vm_record(span, resource_id: Vm.generate_uuid, resource_tags: {}, amount: 2)
    BillingRecord.create(
      project_id: project.id,
      resource_id:,
      resource_name: "vm",
      span:,
      billing_rate_id: vm_rate["id"],
      amount:,
      resource_tags:,
    )
  end

  def create_runner_record(day, amount: 100)
    start = Time.utc(2026, 11, day)
    BillingRecord.create(
      project_id: project.id,
      resource_id: GithubRunner.generate_uuid,
      resource_name: "runner",
      span: Sequel.pg_range(start...(start + 86400)),
      billing_rate_id: runner_rate["id"],
      amount:,
    )
  end

  def series(now)
    described_class.new(project, month_start, month_end, now:).series
  end

  def ms(time) = time.to_i * 1000

  describe "#series" do
    it "returns nil without positive usage" do
      expect(series(now)).to be_nil

      zero_rate = BillingRate.from_resource_properties("InferenceTokens", "gemma-2-2b-it", "global", false, BILLING_RATE_ACTIVE_AT)
      BillingRecord.create(
        project_id: project.id,
        resource_id: Vm.generate_uuid,
        resource_name: "inference endpoint",
        span: Sequel.pg_range(month_start..),
        billing_rate_id: zero_rate["id"],
        amount: 100,
      )

      expect(series(now)).to be_nil
    end

    it "matches the current and projected invoice subtotals" do
      create_vm_record(Sequel.pg_range(month_start..))
      create_runner_record(1)

      result = series(now)

      expect(result[:actual].last).to eq([ms(now), project.current_invoice(end_time: now).subtotal])
      expect(result[:projected].last).to eq([ms(month_end), project.projected_invoice(now:).subtotal])
      expect(result[:projected].first).to eq(result[:actual].last)
      expect(result[:actual].length).to eq(15)
      expect(result[:projected].length).to eq(17)
      expect(result[:cap_ms]).to eq(ms(Time.utc(2026, 11, 29)))
    end

    it "matches the current and projected invoices when records share a slot" do
      slot_tags = {"slot" => "primary-vcpu"}
      resource_id = Vm.generate_uuid
      create_vm_record(Sequel.pg_range(month_start...Time.utc(2026, 11, 10)), resource_id:, resource_tags: slot_tags)
      create_vm_record(Sequel.pg_range(Time.utc(2026, 11, 10)..), resource_id:, resource_tags: slot_tags)

      slot_now = Time.utc(2026, 11, 30, 12)
      result = series(slot_now)

      expect(result[:actual].last).to eq([ms(slot_now), project.current_invoice(end_time: slot_now).subtotal])
      expect(result[:projected].last).to eq([ms(month_end), project.projected_invoice(now: slot_now).subtotal])
      expect(result[:cap_ms]).to eq(ms(Time.utc(2026, 11, 29)))
    end

    it "stays flat past the cap when a slot was scaled down" do
      slot_tags = {"slot" => "primary-vcpu"}
      resource_id = Vm.generate_uuid
      create_vm_record(Sequel.pg_range(month_start...Time.utc(2026, 11, 10)), resource_id:, resource_tags: slot_tags, amount: 4)
      create_vm_record(Sequel.pg_range(Time.utc(2026, 11, 10)..), resource_id:, resource_tags: slot_tags)

      result = series(now)
      subtotals = (result[:actual] + result[:projected]).map(&:last)
      capped_cost = [4 * 9, 2 * 19].sum { (it * 1440 * vm_rate["unit_price"]).round(3) }.round(3)

      expect(subtotals).to eq(subtotals.sort)
      expect(result[:projected].last(3).map(&:last)).to eq([capped_cost] * 3)
      expect(result[:cap_ms]).to eq(ms(Time.utc(2026, 11, 29)))
    end

    it "returns every daily point, clipped to the month" do
      pinned_now = Time.utc(2026, 11, 3, 12)
      create_vm_record(Sequel.pg_range(Time.utc(2026, 10, 25)..))
      create_runner_record(2)
      result = series(pinned_now)

      runner = (100 * runner_rate["unit_price"]).round(3)
      total = ->(vm_minutes, runner_cost) { ((2 * vm_minutes * vm_rate["unit_price"]).round(3) + runner_cost).round(3) }
      capped = 672 * 60

      expect(result.slice(:month_start_ms, :month_end_ms)).to eq(month_start_ms: ms(month_start), month_end_ms: ms(month_end))
      expect(result[:actual]).to eq([
        [ms(Time.utc(2026, 11, 1)), 0.0],
        [ms(Time.utc(2026, 11, 2)), total.call(1440, 0)],
        [ms(Time.utc(2026, 11, 3)), total.call(2880, runner)],
        [ms(pinned_now), total.call(3600, runner)],
      ])
      expect(result[:projected]).to eq([
        [ms(pinned_now), total.call(3600, runner)],
        *(4..30).map { [ms(Time.utc(2026, 11, it)), total.call([(it - 1) * 1440, capped].min, runner)] },
        [ms(month_end), total.call(capped, runner)],
      ])
      expect((result[:actual] + result[:projected]).map(&:last)).to all(be_a(Float))
    end

    it "does not grow after a record ends" do
      create_vm_record(Sequel.pg_range(month_start...Time.utc(2026, 11, 6)))
      result = series(now)
      expected_cost = (2 * 5 * 24 * 60 * vm_rate["unit_price"]).round(3)

      points_after_end = result[:actual].select { |timestamp, _| timestamp >= ms(Time.utc(2026, 11, 6)) }
      expect(points_after_end.map(&:last).uniq).to eq([expected_cost])
      expect(result[:projected].last[1]).to eq(expected_cost)
    end

    it "marks the point before the earliest resource reaches the 672 hour cap" do
      create_vm_record(Sequel.pg_range(Time.utc(2026, 11, 2)..))
      expect(series(now)[:cap_ms]).to eq(ms(Time.utc(2026, 11, 30)))

      create_vm_record(Sequel.pg_range(Time.utc(2026, 11, 1, 12)..))
      expect(series(now)[:cap_ms]).to eq(ms(Time.utc(2026, 11, 29)))
    end

    it "marks the cap of a slot resized off the minute where it is reached" do
      slot_tags = {"slot" => "primary-vcpu"}
      resource_id = Vm.generate_uuid
      resized_at = Time.utc(2026, 11, 10, 8, 15, 20)
      create_vm_record(Sequel.pg_range(month_start...resized_at), resource_id:, resource_tags: slot_tags, amount: 4)
      create_vm_record(Sequel.pg_range(resized_at..), resource_id:, resource_tags: slot_tags)

      expect(series(now)[:cap_ms]).to eq(ms(Time.utc(2026, 11, 29)))
    end

    it "does not mark a cap when no resource reaches 672 hours" do
      create_vm_record(Sequel.pg_range(Time.utc(2026, 11, 3)..))
      expect(series(now)[:cap_ms]).to be_nil
    end
  end
end

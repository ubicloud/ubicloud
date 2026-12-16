# frozen_string_literal: true

class BillingUsage
  DAY = 24 * 60 * 60

  def initialize(project, begin_time, end_time, now:)
    @begin_time = begin_time
    @end_time = end_time
    @now = now
    records = BillingRecord.where(project_id: project.id).overlapping(begin_time, end_time).all
    amount_billed, @duration_billed_records = records.partition { it.billing_rate["billed_by"] == "amount" }
    @priced_amount_billed_records = InvoiceGenerator.priced_records(amount_billed, begin_time, end_time)
  end

  def series
    days = Array.new(((@end_time - @begin_time) / DAY).round + 1) { @begin_time + it * DAY }
    points = (days << @now).uniq.sort.map { [it, *subtotal_at(it)] }
    return if points.last[1].zero?

    actual = points.select { |time, _| time <= @now }
    projected = points.select { |time, _| time >= @now }
    first_capped = points.index { |_, _, capped| capped }

    {
      month_start_ms: milliseconds(@begin_time),
      month_end_ms: milliseconds(@end_time),
      actual: actual.map { |time, subtotal, _| [milliseconds(time), subtotal] },
      projected: projected.map { |time, subtotal, _| [milliseconds(time), subtotal] },
      cap_ms: first_capped && milliseconds(points[first_capped - 1][0]),
    }
  end

  private

  def milliseconds(time)
    time.to_i * 1000
  end

  def subtotal_at(time)
    records = @duration_billed_records.select { it.span.begin < time }
    priced_records = InvoiceGenerator.priced_records(records, @begin_time, time)
    amount_billed_cost = @priced_amount_billed_records.sum { |br, _, _, cost| (br.span.begin < time) ? cost : 0 }
    amount_billed_cost *= InvoiceGenerator.amount_billed_scale(@begin_time, time, now: @now) if time > @now
    subtotal = (priced_records.sum { |_, _, _, cost| cost } + amount_billed_cost).round(3).to_f
    capped = priced_records.any? { |br, _, duration, _| duration < br.duration(@begin_time, time).ceil }
    [subtotal, capped]
  end
end

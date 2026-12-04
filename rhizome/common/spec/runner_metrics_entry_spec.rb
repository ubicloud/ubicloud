# frozen_string_literal: true

require_relative "../lib/runner_metrics_entry"

RSpec.describe RunnerMetricsEntry do
  let(:now) { Time.utc(2026, 11, 2, 14, 0, 0) }

  def entry(seq: 1, time: now.to_i - 5, **values)
    metrics = described_class::METRICS.to_h { |metric| [metric, 1.5] }
    {"seq" => seq, "time" => time}.merge(metrics, values.transform_keys(&:to_s))
  end

  def parse(text)
    described_class.parse(+text, "line")
  end

  describe ".parse" do
    it "returns the entry of a JSON object with exactly the expected keys and plausible values" do
      expect(parse(JSON.generate(entry) + "   \n")).to eq(entry)
    end

    it "rejects text that is not valid UTF-8" do
      expect { parse("{\"\xff\"}".b) }.to raise_error(described_class::Invalid, "line is not valid UTF-8")
    end

    it "rejects text longer than a slot" do
      expect { parse(JSON.generate(entry).ljust(4097)) }.to raise_error(described_class::Invalid, "line is longer than 4096 bytes")
    end

    it "rejects text that is not JSON" do
      expect { parse("{\"seq\":") }.to raise_error(described_class::Invalid, "line is not a JSON object")
    end

    it "rejects nested values" do
      expect { parse("{\"seq\":[1]}") }.to raise_error(described_class::Invalid, "line is not a JSON object")
    end

    it "rejects an object without the expected keys in order" do
      expect { parse(JSON.generate(entry.except("time").merge("time" => now.to_i))) }.to raise_error(described_class::Invalid, "line does not have the expected keys")
    end

    [:seq, :time].product([0, 1.5, 2**53 + 1]).each do |key, value|
      it "rejects #{key} #{value}" do
        expect { parse(JSON.generate(entry(key => value))) }.to raise_error(described_class::Invalid, "line has an invalid #{key}")
      end
    end

    {
      runner_cpu_load_user: 100.5,
      runner_disk_rkb: -1,
      runner_memory_memused: 2**53 + 1,
      runner_queue_ldavg_1: "1",
    }.each do |metric, value|
      it "rejects #{metric} #{value.inspect}" do
        expect { parse(JSON.generate(entry(metric => value))) }.to raise_error(described_class::Invalid, "line has an invalid #{metric}")
      end
    end

    it "rejects an infinite value" do
      expect { parse(JSON.generate(entry(runner_disk_wkb: 7.25)).sub("7.25", "1e400")) }.to raise_error(described_class::Invalid, "line has an invalid runner_disk_wkb")
    end
  end

  describe ".current?" do
    {-3601 => false, -3600 => true, 60 => true, 61 => false}.each do |offset, current|
      it "returns #{current} for a time #{offset} seconds from now" do
        expect(described_class.current?(entry(time: now.to_i + offset), now)).to be(current)
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../lib/runner_metrics_agent"
require "tmpdir"

RSpec.describe RunnerMetricsAgent do
  subject(:agent) { described_class.new(File.open(disk_path, "rb"), out_dir, clock: 0) }

  let(:disk_dir) { Dir.mktmpdir }
  let(:disk_path) { "#{disk_dir}/metrics.raw" }
  let(:out_dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 11, 2, 14, 0, 0) }

  after { FileUtils.rm_rf([disk_dir, out_dir]) }

  def entry(seq, time: now.to_i - 5, **values)
    metrics = RunnerMetricsEntry::METRICS.to_h { |metric| [metric, 1.5] }
    {"seq" => seq, "time" => time}.merge(metrics, values.transform_keys(&:to_s))
  end

  def slot(text)
    text.b.ljust(described_class::SLOT_SIZE - 1) + "\n"
  end

  def sample(seq, **values)
    slot(JSON.generate(entry(seq, **values)))
  end

  # A disk of 4 slots; a sample with seq n belongs in slot n % 4.
  def write_disk(slots)
    buffer = described_class::EMPTY_SLOT * 4
    slots.each { |index, slot| buffer[index * described_class::SLOT_SIZE, described_class::SLOT_SIZE] = slot }
    File.binwrite(disk_path, buffer)
  end

  def out_files
    Dir.children(out_dir).sort.to_h { |file| [file, File.read("#{out_dir}/#{file}")] }
  end

  def line(seq, **values)
    JSON.generate(entry(seq, **values)) + "\n"
  end

  describe "#read_slot" do
    it "returns nil for an empty slot" do
      write_disk({})

      expect(agent.read_slot(1)).to be_nil
    end

    it "checks the encoding of each slot, which share a buffer" do
      write_disk(0 => sample(4), 1 => slot("{\"\xff\"}"))
      expect(agent.read_slot(0)).to eq(entry(4))
      expect { agent.read_slot(1) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 is not valid UTF-8")

      write_disk(1 => sample(5))
      expect(agent.read_slot(1)).to eq(entry(5))
    end

    it "rejects a slot cut off by the end of the disk" do
      write_disk(0 => sample(4))
      agent
      File.truncate(disk_path, 100)

      expect { agent.read_slot(0) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 0 does not end with a newline")
    end

    it "rejects a slot that does not end with a newline" do
      write_disk(1 => JSON.generate(entry(1)).ljust(described_class::SLOT_SIZE))

      expect { agent.read_slot(1) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 does not end with a newline")
    end

    it "rejects a slot that fails the entry checks" do
      write_disk(1 => sample(1, runner_cpu_load_user: 100.5))

      expect { agent.read_slot(1) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 has an invalid runner_cpu_load_user")
    end

    it "rejects a slot whose seq does not belong in it" do
      write_disk(1 => sample(2))

      expect { agent.read_slot(1) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 has an invalid seq")
    end
  end

  describe "#read_ring" do
    it "returns the entries of the max_new seqs after the last one read, reading only their slots" do
      write_disk(1 => sample(1), 2 => sample(2), 3 => slot("{"))

      expect(agent.read_ring(2)).to eq([entry(1), entry(2)])
    end

    it "orders the entries by seq when the ring wrapped since the last read" do
      write_disk(1 => sample(5), 2 => sample(2), 3 => sample(3), 0 => sample(4))

      expect(agent.read_ring(6)).to eq([entry(2), entry(3), entry(4), entry(5)])
    end

    it "fails for a seq more than max_new after the last one read" do
      write_disk(1 => sample(5))

      expect { agent.read_ring(2) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 has seq 5, more than 2 after seq 0")
    end

    it "reads a slot again before failing, as it can be read while the guest writes it" do
      write_disk(1 => sample(1).byteslice(0, 100).ljust(described_class::SLOT_SIZE, "\0"))
      expect(agent).to receive(:sleep).with(1) { write_disk(1 => sample(1)) }

      expect(agent.read_ring(1)).to eq([entry(1)])
    end

    it "fails when the slot is still invalid when read again" do
      write_disk(1 => slot("{"))
      expect(agent).to receive(:sleep).with(1)

      expect { agent.read_ring(1) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 1 is not a JSON object")
    end
  end

  describe "#tick" do
    def tick(clock = 0)
      agent.tick(now: now, clock: clock)
    end

    it "writes the samples written since the last tick into the next file" do
      write_disk(1 => sample(1), 2 => sample(2))
      tick
      expect(out_files).to eq("0.jsonl" => line(1) + line(2))

      write_disk(1 => sample(1), 2 => sample(2), 3 => sample(3))
      tick
      tick
      expect(out_files).to eq("0.jsonl" => line(1) + line(2), "1.jsonl" => line(3))
    end

    it "reuses file names after MAX_FILES files" do
      stub_const("#{described_class}::MAX_FILES", 2)
      (1..3).each do |seq|
        write_disk(seq => sample(seq))
        tick
      end

      expect(out_files).to eq("0.jsonl" => line(3), "1.jsonl" => line(2))
    end

    it "writes nothing for an empty disk" do
      write_disk({})

      tick
      expect(out_files).to eq({})
    end

    it "accepts as many seqs as the writer can write since the last one read, or since the agent started" do
      write_disk(1 => sample(1), 2 => sample(2), 3 => sample(3), 0 => sample(4))
      tick
      expect(out_files).to eq("0.jsonl" => line(1) + line(2) + line(3))

      write_disk(1 => sample(5), 2 => sample(6), 3 => sample(3), 0 => sample(4))
      tick(28)
      expect(out_files).to eq("0.jsonl" => line(1) + line(2) + line(3), "1.jsonl" => line(4) + line(5) + line(6))

      write_disk(1 => sample(5), 2 => sample(6), 3 => sample(11), 0 => sample(4))
      expect { tick(41) }.to raise_error(RunnerMetricsEntry::Invalid, "slot 3 has seq 11, more than 2 after seq 6")
    end

    it "reads further while the writer skips seqs for a missing metric" do
      write_disk(1 => sample(1))
      tick
      tick(15)
      tick(30)
      write_disk(1 => sample(5))
      tick(45)

      expect(out_files).to eq("0.jsonl" => line(1), "1.jsonl" => line(5))
    end

    it "skips samples written while the VM's clock was off" do
      write_disk(1 => sample(1, time: now.to_i + 61))
      tick
      expect(out_files).to eq({})

      write_disk(1 => sample(1, time: now.to_i + 61), 2 => sample(2))
      tick
      expect(out_files).to eq("0.jsonl" => line(2))
    end
  end

  describe "#run" do
    it "writes new samples, then sleeps for the interval, until stopped" do
      write_disk(1 => sample(1, time: Time.now.to_i))
      expect(agent).to receive(:sleep).with(15).and_raise(StopIteration)

      agent.run
      expect(out_files.keys).to eq(["0.jsonl"])
    end
  end
end

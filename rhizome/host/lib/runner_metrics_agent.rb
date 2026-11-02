# frozen_string_literal: true

require "json"
require_relative "../../common/lib/runner_metrics_entry"

# Copies new samples from a runner VM's metrics disk, a ring of JSON lines
# padded to SLOT_SIZE, into JSON lines files. The guest controls the disk, so
# every slot read is validated, and invalid data is treated as an attack.
class RunnerMetricsAgent
  SLOT_SIZE = RunnerMetricsEntry::SLOT_SIZE
  EMPTY_SLOT = ("\0" * SLOT_SIZE).b.freeze
  MAX_FILES = 120
  RETRY_DELAY = 1
  INTERVAL = 15

  def initialize(disk, out_dir, clock: Process.clock_gettime(Process::CLOCK_MONOTONIC))
    @disk = disk
    @slot_count = disk.size / SLOT_SIZE
    # Reused for every slot, as a host runs an agent per runner VM.
    @slot = +""
    @out_dir = out_dir
    @last_seq = 0
    # The agent starts with its VM, whose disk is empty then.
    @last_seq_clock = clock - INTERVAL
    @write_count = -1
  end

  # Returns the entries of the max_new seqs after the last one read, ordered
  # by seq, reading only their slots.
  def read_ring(max_new)
    entries = []
    [max_new, @slot_count].min.times do |offset|
      index = (@last_seq + 1 + offset) % @slot_count
      entry = begin
        read_slot(index)
      rescue RunnerMetricsEntry::Invalid
        # A slot read while the guest writes it can be torn, so this reads the
        # slot again before treating invalid data as an attack.
        sleep RETRY_DELAY
        read_slot(index)
      end
      # An empty slot or an older entry: the guest hasn't written this seq yet.
      next unless entry && entry["seq"] > @last_seq

      fail RunnerMetricsEntry::Invalid, "slot #{index} has seq #{entry["seq"]}, more than #{max_new} after seq #{@last_seq}" if entry["seq"] > @last_seq + max_new
      entries << entry
    end
    # Unordered only if the ring wrapped since the last read.
    entries.sort_by! { |entry| entry["seq"] }
  end

  def read_slot(index)
    slot = @disk.pread(SLOT_SIZE, index * SLOT_SIZE, @slot)
    return if slot == EMPTY_SLOT

    fail RunnerMetricsEntry::Invalid, "slot #{index} does not end with a newline" unless slot.end_with?("\n")

    entry = RunnerMetricsEntry.parse(slot, "slot #{index}")
    fail RunnerMetricsEntry::Invalid, "slot #{index} has an invalid seq" unless entry["seq"] % @slot_count == index

    entry
  end

  # Writes the samples written since the last tick into the next of MAX_FILES
  # files, so the files are reused rather than cleaned up.
  def tick(now: Time.now, clock: Process.clock_gettime(Process::CLOCK_MONOTONIC))
    # The writer also takes 15 seconds for a seq it skips for a missing metric,
    # so this counts from when the last seq was read.
    max_new = ((clock - @last_seq_clock) / RunnerMetricsEntry::MIN_SAMPLE_INTERVAL).to_i + 2
    entries = read_ring(max_new)
    return if entries.empty?

    @last_seq = entries.last["seq"]
    @last_seq_clock = clock
    entries.select! { |entry| RunnerMetricsEntry.current?(entry, now) }
    write_entries(entries) unless entries.empty?
  end

  def write_entries(entries)
    @write_count += 1
    @write_count = 0 if @write_count == MAX_FILES
    path = "#{@out_dir}/#{@write_count}.jsonl"
    tmp_path = "#{path}.tmp"
    File.open(tmp_path, "w") do |f|
      entries.each { |entry| f.puts(JSON.generate(entry)) }
    end
    File.rename(tmp_path, path)
  end

  def run
    loop do
      tick
      sleep INTERVAL
    end
  end
end

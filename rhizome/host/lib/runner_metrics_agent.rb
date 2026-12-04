# frozen_string_literal: true

require "json"
require_relative "../../common/lib/runner_metrics_entry"

# Copies new samples from a runner VM's metrics disk, a ring of JSON lines
# padded to SLOT_SIZE, into JSON lines files. The guest controls the disk, so
# every slot is validated, and invalid data is treated as an attack.
class RunnerMetricsAgent
  SLOT_SIZE = RunnerMetricsEntry::SLOT_SIZE
  EMPTY_SLOT = ("\0" * SLOT_SIZE).b.freeze
  MAX_FILES = 120
  RETRY_DELAY = 1
  # The guest writer takes 15 seconds per sample, so a lower bound on that.
  MIN_SAMPLE_INTERVAL = 14

  def initialize(disk, out_dir)
    @disk = disk
    @slot_count = disk.size / SLOT_SIZE
    # Reused for every slot, as a host runs an agent per runner VM.
    @slot = String.new(capacity: SLOT_SIZE)
    @out_dir = out_dir
    @last_seq = 0
    @last_clock = nil
  end

  # Validates every written slot, and returns the newest seq, or nil for an
  # empty disk, and the entries newer than the last written one, by seq.
  def read_ring
    newest_seq = nil
    fresh = []
    @slot_count.times do |index|
      next unless (entry = read_slot(index))

      seq = entry["seq"]
      newest_seq = seq if newest_seq.nil? || seq > newest_seq
      fresh << entry if seq > @last_seq
    end
    [newest_seq, fresh.sort_by! { |entry| entry["seq"] }]
  end

  def read_slot(index)
    slot = @disk.pread(SLOT_SIZE, index * SLOT_SIZE, @slot)
    return if slot == EMPTY_SLOT

    fail RunnerMetricsEntry::Invalid, "slot #{index} does not end with a newline" unless slot.end_with?("\n")

    entry = RunnerMetricsEntry.parse(slot, "slot #{index}")
    fail RunnerMetricsEntry::Invalid, "slot #{index} has an invalid seq" unless entry["seq"] % @slot_count == index

    entry
  end

  # A slot read while the guest writes it can be torn, so this reads the disk
  # again before treating invalid data as an attack.
  def read_entries
    read_ring
  rescue RunnerMetricsEntry::Invalid
    sleep RETRY_DELAY
    read_ring
  end

  # Writes the samples newer than the last written one into a file named by
  # the newest seq, so the files are reused rather than cleaned up.
  def tick(now: Time.now, clock: Process.clock_gettime(Process::CLOCK_MONOTONIC))
    newest_seq, fresh = read_entries
    # The first tick can find a whole ring.
    max_fresh = @last_clock ? ((clock - @last_clock) / MIN_SAMPLE_INTERVAL).to_i + 2 : @slot_count
    @last_clock = clock
    return unless newest_seq

    fail RunnerMetricsEntry::Invalid, "newest seq went back from #{@last_seq} to #{newest_seq}" if newest_seq < @last_seq
    return if fresh.empty?
    fail RunnerMetricsEntry::Invalid, "#{fresh.size} new samples, more than #{max_fresh}" if fresh.size > max_fresh

    @last_seq = newest_seq
    fresh.select! { |entry| RunnerMetricsEntry.current?(entry, now) }
    write_entries(fresh, newest_seq % MAX_FILES) unless fresh.empty?
  end

  def write_entries(entries, number)
    path = "#{@out_dir}/#{number}.jsonl"
    tmp_path = "#{path}.tmp"
    File.open(tmp_path, "w") do |f|
      entries.each { |entry| f.puts(JSON.generate(entry)) }
    end
    File.rename(tmp_path, path)
  end

  def run
    loop do
      tick
      sleep 5
    end
  end
end

# frozen_string_literal: true

require "json"

# Checks a runner metrics entry that a guest wrote, as a JSON object of
# exactly KEYS. The guest controls every byte of it, so anything else is
# treated as an attack by the callers.
module RunnerMetricsEntry
  class Invalid < StandardError; end

  # Guests write entries into a ring of slots, 32 minutes of samples.
  SLOT_SIZE = 4096
  SLOTS = 128
  RING_SIZE = SLOTS * SLOT_SIZE
  # The guest writer takes 15 seconds per seq, so a lower bound on that.
  MIN_SAMPLE_INTERVAL = 14

  MAX_AGE = 60 * 60
  MAX_CLOCK_SKEW = 60
  MAX_VALUE = 2**53
  PERCENT_METRICS = %w[
    runner_cpu_load_user runner_cpu_load_nice runner_cpu_load_system runner_cpu_load_iowait runner_cpu_load_steal
    runner_filesystems_fsused_percent
  ].freeze
  KEYS = %w[
    seq time
    runner_cpu_load_user runner_cpu_load_nice runner_cpu_load_system runner_cpu_load_iowait runner_cpu_load_steal
    runner_queue_ldavg_1 runner_queue_ldavg_5 runner_queue_ldavg_15
    runner_memory_memused runner_memory_avail runner_memory_cached
    runner_filesystems_fsused_percent
    runner_disk_rkb runner_disk_wkb
    runner_net_dev_rxkb runner_net_dev_txkb
  ].freeze
  INTEGER_KEYS = %w[seq time].freeze
  METRICS = (KEYS - INTEGER_KEYS).freeze
  METRIC_MAXIMUMS = METRICS.to_h { |metric| [metric, PERCENT_METRICS.include?(metric) ? 100 : MAX_VALUE] }.freeze

  # Returns the entry parsed from text, named in errors by name, as errors
  # carry no guest data. Sets text's encoding, so callers pass their own string.
  def self.parse(text, name)
    text.force_encoding(Encoding::UTF_8)
    fail Invalid, "#{name} is not valid UTF-8" unless text.valid_encoding?
    fail Invalid, "#{name} is longer than #{SLOT_SIZE} bytes" if text.bytesize > SLOT_SIZE

    entry = begin
      JSON.parse(text, max_nesting: 1)
    rescue JSON::ParserError
      raise Invalid, "#{name} is not a JSON object"
    end
    fail Invalid, "#{name} does not have the expected keys" unless entry.is_a?(Hash) && entry.keys == KEYS

    INTEGER_KEYS.each do |key|
      value = entry[key]
      fail Invalid, "#{name} has an invalid #{key}" unless value.is_a?(Integer) && value > 0 && value <= MAX_VALUE
    end

    METRIC_MAXIMUMS.each do |metric, max|
      value = entry[metric]
      unless value.is_a?(Numeric) && value.finite? && value >= 0 && value <= max
        fail Invalid, "#{name} has an invalid #{metric}"
      end
    end

    entry
  end

  # Whether an entry's time is close to now. If not, callers skip the entry, as
  # a job may change its VM's clock.
  def self.current?(entry, now)
    now = now.to_i
    entry["time"].between?(now - MAX_AGE, now + MAX_CLOCK_SKEW)
  end
end

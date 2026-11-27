# frozen_string_literal: true

require "base64"
require_relative "../rhizome/common/lib/runner_metrics_entry"

# sysstat in a runner VM writes a sample every 15 seconds into a ring of
# fixed-size JSON lines: its unencrypted metrics disk on metal, or a tmpfs
# file elsewhere.
module GithubRunnerMetrics
  Entry = RunnerMetricsEntry

  GUEST_WRITER = <<~'WRITER'
    #!/bin/bash
    set -euo pipefail
    # sadf prints decimals in the locale's format.
    export LC_ALL=C
    ring=$1
    slot_size=4096
    if [ -b "$ring" ]; then
      size=$(blockdev --getsize64 "$ring")
      # Past the guest page cache, so the host reads each write.
      direct=(oflag=direct)
    else
      size=$(stat -c %s "$ring")
      direct=()
    fi
    slots=$((size / slot_size))
    # On tmpfs, so that a full root disk doesn't stop the samples.
    sa=$RUNTIME_DIRECTORY/sa
    # Ubuntu 26.04 moved sadc to libexec.
    sadc=/usr/lib/sysstat/sadc
    [ -x "$sadc" ] || sadc=/usr/libexec/sysstat/sadc
    # Sample only the root disk and the default route's interface.
    root=$(findmnt -no SOURCE /)
    disk=$(lsblk -no pkname "$root")
    disk=${disk:-$(basename "$root")}
    iface=$(ip -o route show default | sed -n '1s/.* dev \([^ ]*\).*/\1/p')
    flags=(
      -u # CPU
      -r # memory
      -q # load average
      -d --dev="$disk" # disk I/O
      -n DEV --iface="$iface" # network I/O
      -F MOUNT --fs=/ # root file system usage
    )
    # Continue after the newest seq on the ring if this service restarted.
    seq=$(tr -d '\0' < "$ring" | sed -n 's/^{"seq":\([0-9]*\),.*/\1/p' | sort -n | tail -n 1)
    seq=${seq:-0}
    while true; do
      seq=$((seq + 1))
      # sadc appends, so start over with two records 15 seconds apart, for rates.
      rm -f "$sa"
      "$sadc" -S XDISK 15 2 "$sa"
      # The flat JSON line RunnerMetricsEntry accepts, or nothing if a metric is missing.
      line=$(sadf -j "$sa" -- "${flags[@]}" | jq -c --argjson seq "$seq" '
        # The only interval, between the two records.
        .sysstat.hosts[0].statistics[0] as $s |
        {
          seq: $seq,
          time: ($s.timestamp | "\(.date)T\(.time)Z" | fromdateiso8601),
          runner_cpu_load_user: $s["cpu-load"][0].user,
          runner_cpu_load_nice: $s["cpu-load"][0].nice,
          runner_cpu_load_system: $s["cpu-load"][0].system,
          runner_cpu_load_iowait: $s["cpu-load"][0].iowait,
          runner_cpu_load_steal: $s["cpu-load"][0].steal,
          runner_queue_ldavg_1: $s.queue["ldavg-1"],
          runner_queue_ldavg_5: $s.queue["ldavg-5"],
          runner_queue_ldavg_15: $s.queue["ldavg-15"],
          runner_memory_memused: $s.memory.memused,
          runner_memory_avail: $s.memory.avail,
          runner_memory_cached: $s.memory.cached,
          runner_filesystems_fsused_percent: $s.filesystems[0]["%fsused"],
          runner_disk_rkb: $s.disk[0].rkB,
          runner_disk_wkb: $s.disk[0].wkB,
          runner_net_dev_rxkb: $s.network["net-dev"][0].rxkB,
          runner_net_dev_txkb: $s.network["net-dev"][0].txkB
        } | select(all(.[]; type == "number"))')
      if [ -z "$line" ]; then
        echo "skipping a sample with a missing metric" >&2
        continue
      fi
      # Pad to one slot and write it at seq % slots.
      printf '%-*s\n' $((slot_size - 1)) "$line" |
        dd of="$ring" bs="$slot_size" seek=$((seq % slots)) count=1 iflag=fullblock "${direct[@]}" conv=notrunc status=none
    done
  WRITER

  DISK_UNIT = <<~UNIT
    [Unit]
    Description=Ubicloud runner metrics writer
    ConditionPathExists=/dev/disk/by-id/virtio-ubicloud-metrics
    ConditionPathExists=|/usr/lib/sysstat/sadc
    ConditionPathExists=|/usr/libexec/sysstat/sadc

    [Service]
    RuntimeDirectory=ubicloud-metrics
    ExecStart=/usr/local/bin/ubicloud-metrics-writer /dev/disk/by-id/virtio-ubicloud-metrics
    Restart=always
    RestartSec=5
  UNIT

  # Without a host to read a disk, the ring is a file monitor reads over SSH.
  FILE_UNIT = <<~UNIT
    [Unit]
    Description=Ubicloud runner metrics writer
    ConditionPathExists=|/usr/lib/sysstat/sadc
    ConditionPathExists=|/usr/libexec/sysstat/sadc

    [Service]
    RuntimeDirectory=ubicloud-metrics
    RuntimeDirectoryPreserve=yes
    ExecStartPre=/usr/bin/truncate -s #{Entry::RING_SIZE} /run/ubicloud-metrics/ring
    ExecStart=/usr/local/bin/ubicloud-metrics-writer /run/ubicloud-metrics/ring
    Restart=always
    RestartSec=5
  UNIT

  # Base64 survives the comment stripping in setup_environment.
  def self.install_command(metal:)
    unit = metal ? DISK_UNIT : FILE_UNIT
    NetSsh.command(<<~COMMAND, writer: Base64.strict_encode64(GUEST_WRITER), unit: Base64.strict_encode64(unit))
      echo :writer | base64 -d | sudo tee /usr/local/bin/ubicloud-metrics-writer > /dev/null
      sudo chmod 755 /usr/local/bin/ubicloud-metrics-writer
      echo :unit | base64 -d | sudo tee /etc/systemd/system/ubicloud-metrics-writer.service > /dev/null
      sudo systemctl daemon-reload
      sudo systemctl start ubicloud-metrics-writer.service
    COMMAND
  end

  # samples: Prometheus samples to import
  # acks: "<vm> <file>" lines of the files they are from
  # errors: what is wrong with the output of each VM that has none of the
  # above, by VM name
  # missing: names of VMs without a running agent
  Output = Data.define(:samples, :acks, :errors, :missing)

  # Parses runner-metrics-collect output. An agent may be compromised by the
  # guest, so this checks entries like the agent does, and drops everything
  # from a VM with an invalid one, or that the collector reports as invalid.
  def self.parse(output, labels_by_vm_name)
    result = Output.new(+"", [], {}, [])
    output.b.each_line(chomp: true).map { it.split(" ", 3) }.group_by(&:first).each do |vm_name, lines|
      unless (labels = labels_by_vm_name[vm_name])
        result.errors[vm_name] = "output for an unknown VM"
        next
      end

      if lines == [[vm_name]]
        result.missing << vm_name
        next
      end

      entries = lines.map do |_, file, text|
        fail Entry::Invalid, text if file == "invalid"
        fail Entry::Invalid, "a line has no entry" unless text

        [file, Entry.parse(text, "entry")]
      end
      label_text = label_text(labels)
      entries.each { |_, entry| add_samples(result.samples, entry, label_text) }
      result.acks.concat(entries.map { |file, _| "#{vm_name} #{file}" }.uniq)
    rescue Entry::Invalid => ex
      result.errors[vm_name] = ex.message
    end

    result
  end

  def self.label_text(labels)
    labels.map { |key, value| "#{key}=\"#{value}\"" }.join(",")
  end

  def self.add_samples(samples, entry, label_text)
    time_ms = entry["time"] * 1000
    entry.each do |key, value|
      samples << "#{key}{#{label_text}} #{value} #{time_ms}\n" unless Entry::INTEGER_KEYS.include?(key)
    end
  end
end

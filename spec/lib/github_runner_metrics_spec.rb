# frozen_string_literal: true

RSpec.describe GithubRunnerMetrics do
  def entry(**values)
    metrics = described_class::Entry::METRICS.to_h { |metric| [metric, 0] }
    {"seq" => 1, "time" => 1793628005}.merge(metrics, values.transform_keys(&:to_s))
  end

  def json(**)
    JSON.generate(entry(**))
  end

  def samples(labels, **values)
    e = entry(**values)
    described_class::Entry::METRICS.map { |metric| "#{metric}{#{labels}} #{e[metric]} #{e["time"] * 1000}\n" }.join
  end

  def parse(*lines)
    labels_by_vm_name = {"vmaaaaaa" => {"ubicloud_resource_id" => "gr1", "vm" => "vm1"}, "vmbbbbbb" => {"ubicloud_resource_id" => "gr2", "vm" => "vm2"}}
    described_class.parse(lines.map { "#{it}\n" }.join, labels_by_vm_name, now: Time.at(1793628035)).to_h
  end

  def install_command(unit)
    <<~COMMAND
      echo #{Base64.strict_encode64(described_class::GUEST_WRITER).shellescape} | base64 -d | sudo tee /usr/local/bin/ubicloud-metrics-writer > /dev/null
      sudo chmod 755 /usr/local/bin/ubicloud-metrics-writer
      echo #{Base64.strict_encode64(unit).shellescape} | base64 -d | sudo tee /etc/systemd/system/ubicloud-metrics-writer.service > /dev/null
      sudo systemctl daemon-reload
      sudo systemctl start ubicloud-metrics-writer.service
    COMMAND
  end

  it "installs the guest writer as a service writing to the metrics disk on metal" do
    expect(described_class.install_command(metal: true)).to eq(install_command(described_class::DISK_UNIT))
  end

  it "installs the guest writer as a service writing to a ring file elsewhere" do
    expect(described_class.install_command(metal: false)).to eq(install_command(described_class::FILE_UNIT))
  end

  it "writes the keys the entry checks expect, in order" do
    expect(described_class::GUEST_WRITER.scan(/^      (\w+): \S/).flatten).to eq(described_class::Entry::KEYS)
  end

  it "charts every metric the entry checks expect" do
    queries = Metrics::GITHUB_RUNNER_METRICS.values.flat_map(&:series).map(&:query)

    expect(queries.map { it[/runner_\w+/] }.sort).to eq(described_class::Entry::METRICS.sort)
  end

  describe ".parse" do
    it "turns each entry into samples with its VM's labels, and acks each file once" do
      expect(parse(
        "vmaaaaaa 1.jsonl #{json(runner_queue_ldavg_1: 0.5)}",
        "vmaaaaaa 1.jsonl #{json(seq: 2, time: 1793628020)}",
        "vmaaaaaa 3.jsonl #{json(seq: 3, time: 1793628035)}",
        "vmbbbbbb 7.jsonl #{json(runner_memory_memused: 8192)}",
      )).to eq({
        samples: samples('ubicloud_resource_id="gr1",vm="vm1"', runner_queue_ldavg_1: 0.5) +
          samples('ubicloud_resource_id="gr1",vm="vm1"', time: 1793628020) +
          samples('ubicloud_resource_id="gr1",vm="vm1"', time: 1793628035) +
          samples('ubicloud_resource_id="gr2",vm="vm2"', runner_memory_memused: 8192),
        acks: ["vmaaaaaa 1.jsonl", "vmaaaaaa 3.jsonl", "vmbbbbbb 7.jsonl"],
        errors: [],
        missing: [],
      })
    end

    it "skips samples whose time is off, and still acks their files" do
      expect(parse(
        "vmaaaaaa 1.jsonl #{json(time: 1793628035 - 3601)}",
        "vmaaaaaa 2.jsonl #{json(seq: 2, time: 1793628035 + 61)}",
        "vmaaaaaa 3.jsonl #{json(seq: 3, time: 1793628035)}",
      )).to eq({
        samples: samples('ubicloud_resource_id="gr1",vm="vm1"', time: 1793628035),
        acks: ["vmaaaaaa 1.jsonl", "vmaaaaaa 2.jsonl", "vmaaaaaa 3.jsonl"],
        errors: [],
        missing: [],
      })
    end

    it "returns the VMs without a running agent" do
      expect(parse("vmaaaaaa", "vmbbbbbb 7.jsonl #{json}")).to eq({
        samples: samples('ubicloud_resource_id="gr2",vm="vm2"'),
        acks: ["vmbbbbbb 7.jsonl"],
        errors: [],
        missing: ["vmaaaaaa"],
      })
    end

    {
      "1.jsonl " => "entry is not a JSON object",
      "1.jsonl" => "entry is not a JSON object",
      "1.jsonl [1793628005]" => "entry does not have the expected keys",
      "1.jsonl {\"\xff\":1}" => "entry is not valid UTF-8",
      "1.jsonl {\"time\":1,\"x{} 1 1\\nrunner_cpu_load_user{ubicloud_resource_id=\\\"gr2\\\"}\":1}" => "entry does not have the expected keys",
    }.each do |line, error|
      it "drops everything from the VM whose output has #{line.inspect}, and only that" do
        expect(parse("vmaaaaaa 0.jsonl #{json}", "vmaaaaaa #{line}", "vmbbbbbb 7.jsonl #{json}")).to eq({
          samples: samples('ubicloud_resource_id="gr2",vm="vm2"'),
          acks: ["vmbbbbbb 7.jsonl"],
          errors: ["vmaaaaaa: #{error}"],
          missing: [],
        })
      end
    end

    it "reports output for an unknown VM" do
      expect(parse("vmcccccc 1.jsonl #{json}")).to eq({samples: "", acks: [], errors: ["output for an unknown VM"], missing: []})
    end
  end

  describe ".parse_ring" do
    let(:now) { Time.utc(2026, 11, 2, 14, 0, 0) }

    def parse_ring(*lines)
      described_class.parse_ring(lines.map { "#{it}\n" }.join, {"ubicloud_resource_id" => "gr1", "vm" => "vm1"}, after: 3, now:)
    end

    def ring_samples(**)
      samples('ubicloud_resource_id="gr1",vm="vm1"', **)
    end

    it "returns the samples of the lines newer than the given seq, and the newest seq" do
      newer = {seq: 5, time: now.to_i - 5, runner_queue_ldavg_1: 0.5}
      new = {seq: 4, time: now.to_i - 20}

      expect(parse_ring(json(**newer), json(**new))).to eq([ring_samples(**newer) + ring_samples(**new), 5])
    end

    it "returns the given seq when there are no new lines" do
      expect(parse_ring).to eq(["", 3])
    end

    it "skips lines written while the clock was off, or too long ago" do
      old = json(seq: 4, time: now.to_i - 3601)
      current = {seq: 5, time: now.to_i}
      future = json(seq: 6, time: now.to_i + 61)

      expect(parse_ring(old, json(**current), future)).to eq([ring_samples(**current), 6])
    end

    it "rejects a line that fails the entry checks" do
      expect { parse_ring('{"seq":4}') }.to raise_error(described_class::Entry::Invalid, "ring line does not have the expected keys")
    end

    it "rejects a line that is not newer than the given seq" do
      expect { parse_ring(json(seq: 3, time: now.to_i)) }.to raise_error(described_class::Entry::Invalid, "ring line has seq 3, not newer than 3")
    end
  end
end

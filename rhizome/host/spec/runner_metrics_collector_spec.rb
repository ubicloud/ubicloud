# frozen_string_literal: true

require_relative "../lib/runner_metrics_collector"
require "fileutils"
require "stringio"
require "tmpdir"

RSpec.describe RunnerMetricsCollector do
  subject(:collector) { described_class.new(root) }

  let(:root) { Dir.mktmpdir }

  after { FileUtils.rm_rf(root) }

  def write_file(vm_name, file, content)
    FileUtils.mkdir_p("#{root}/#{vm_name}")
    File.write("#{root}/#{vm_name}/#{file}", content)
  end

  def read(*vm_names)
    out = StringIO.new
    collector.read(vm_names, out)
    out.string
  end

  describe "#read" do
    it "writes a line per entry in the files of the given VMs" do
      write_file("vmaaaaaa", "2.jsonl", "{\"time\":2}\n")
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmaaaaaa", "3.jsonl.tmp", "{\"time\":3}\n")
      write_file("vmbbbbbb", "7.jsonl", "{\"time\":7}\n{\"time\":8}\n")
      write_file("vmcccccc", "9.jsonl", "{\"time\":9}\n")

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq(<<~OUT)
        vmaaaaaa 1.jsonl {"time":1}
        vmaaaaaa 2.jsonl {"time":2}
        vmbbbbbb 7.jsonl {"time":7}
        vmbbbbbb 7.jsonl {"time":8}
      OUT
    end

    it "writes only the name of a VM whose directory is missing or not readable yet" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmcccccc", "9.jsonl", "{\"time\":9}\n")
      File.chmod(0, "#{root}/vmaaaaaa")

      expect(read("vmaaaaaa", "vmbbbbbb", "vmcccccc")).to eq("vmaaaaaa\nvmbbbbbb\nvmcccccc 9.jsonl {\"time\":9}\n")
    ensure
      File.chmod(0o700, "#{root}/vmaaaaaa")
    end

    it "skips files that went away since listing them" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmaaaaaa", "2.jsonl", "{\"time\":2}\n")
      expect(Dir).to receive(:children).with("#{root}/vmaaaaaa", encoding: Encoding::BINARY).and_wrap_original { |original, dir, **kw| original.call(dir, **kw).tap { File.unlink("#{dir}/1.jsonl") } }
      allow(Dir).to receive(:children).and_call_original

      expect(read("vmaaaaaa")).to eq("vmaaaaaa 2.jsonl {\"time\":2}\n")
    end

    it "skips a file whose name is not valid UTF-8" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmbbbbbb", "2.jsonl", "{\"time\":2}\n")
      # macOS refuses such names, so add one to what Linux would list.
      expect(Dir).to receive(:children).with("#{root}/vmaaaaaa", encoding: Encoding::BINARY).and_wrap_original { |original, dir, **kw| original.call(dir, **kw) << (+"\xff.jsonl").force_encoding(kw[:encoding]) }
      allow(Dir).to receive(:children).and_call_original

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 1.jsonl {\"time\":1}\nvmbbbbbb 2.jsonl {\"time\":2}\n")
    end

    it "ends each line, so that an agent can't add to the next one" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}")
      write_file("vmbbbbbb", "2.jsonl", "{\"time\":2}\n")

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 1.jsonl {\"time\":1}\nvmbbbbbb 2.jsonl {\"time\":2}\n")
    end

    it "does not follow or wait for anything that is not a file an agent writes" do
      dir = "#{root}/vmaaaaaa"
      write_file("vmbbbbbb", "1.jsonl", "{\"time\":1}\n")
      FileUtils.mkdir_p(dir)
      File.symlink("#{root}/vmbbbbbb/1.jsonl", "#{dir}/1.jsonl")
      File.mkfifo("#{dir}/2.jsonl")
      FileUtils.mkdir("#{dir}/3.jsonl")
      write_file("vmaaaaaa", "4.jsonl", "")
      write_file("vmaaaaaa", "5.jsonl", "x" * (described_class::MAX_SIZE + 1))
      write_file("vmaaaaaa", "6.jsonl", "\n" * 129)
      write_file("vmaaaaaa", "1000.jsonl", "{\"time\":1}\n")
      File.write("#{dir}/7.jsonl", "{}\n", perm: 0)

      expect(read("vmaaaaaa")).to eq((1..7).map { |n| "vmaaaaaa #{n}.jsonl \n" }.join)
    end

    it "does not wait for a file an agent holds a write lease on" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmbbbbbb", "2.jsonl", "{\"time\":2}\n")
      # Linux fails a non-blocking open of such a file, and macOS has no leases.
      expect(File).to receive(:open).with("#{root}/vmaaaaaa/1.jsonl", File::RDONLY | File::NOFOLLOW | File::NONBLOCK).and_raise(Errno::EAGAIN)
      allow(File).to receive(:open).and_call_original

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 1.jsonl \nvmbbbbbb 2.jsonl {\"time\":2}\n")
    end

    it "treats a file emptied while it is read as one an agent doesn't write" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      expect_any_instance_of(File).to receive(:read).and_return(nil)

      expect(read("vmaaaaaa")).to eq("vmaaaaaa 1.jsonl \n")
    end

    it "leaves files past the size limit for the next read" do
      line = "x" * (described_class::MAX_SIZE / 2)
      write_file("vmaaaaaa", "1.jsonl", line)
      write_file("vmaaaaaa", "2.jsonl", line)
      write_file("vmaaaaaa", "3.jsonl", "{\"time\":3}\n")
      write_file("vmbbbbbb", "4.jsonl", "{\"time\":4}\n")

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 1.jsonl #{line}\nvmaaaaaa 2.jsonl #{line}\nvmbbbbbb 4.jsonl {\"time\":4}\n")
    end

    it "rejects an invalid VM name" do
      expect { read("../etc") }.to raise_error(RuntimeError, "invalid VM name: \"../etc\"")
    end
  end

  describe "#ack" do
    it "deletes the named files" do
      write_file("vmaaaaaa", "1.jsonl", "{}\n")
      write_file("vmaaaaaa", "2.jsonl", "{}\n")

      collector.ack(["vmaaaaaa 1.jsonl"])
      expect(Dir.children("#{root}/vmaaaaaa")).to eq(["2.jsonl"])
    end

    it "skips files that went away or became a directory" do
      write_file("vmaaaaaa", "1.jsonl", "{}\n")
      FileUtils.mkdir("#{root}/vmaaaaaa/3.jsonl")

      collector.ack(["vmbbbbbb 1.jsonl", "vmaaaaaa 2.jsonl", "vmaaaaaa 3.jsonl", "vmaaaaaa 1.jsonl"])
      expect(Dir.children("#{root}/vmaaaaaa")).to eq(["3.jsonl"])
    end

    it "rejects an invalid file name" do
      expect { collector.ack(["vmaaaaaa ../x.jsonl"]) }.to raise_error(RuntimeError, "invalid file name: \"../x.jsonl\"")
    end
  end
end

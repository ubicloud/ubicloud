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

    it "reports a VM with a file name its agent wouldn't write" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      write_file("vmaaaaaa", "1000.jsonl", "{\"time\":1}\n")
      write_file("vmbbbbbb", "2.jsonl", "{\"time\":2}\n")

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa invalid unexpected file name\nvmbbbbbb 2.jsonl {\"time\":2}\n")
    end

    it "reports a VM with a file name that is not valid UTF-8" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      # macOS refuses such names, so add one to what Linux would list.
      expect(Dir).to receive(:children).with("#{root}/vmaaaaaa", encoding: Encoding::BINARY).and_wrap_original { |original, dir, **kw| original.call(dir, **kw) << (+"\xff.jsonl").force_encoding(kw[:encoding]) }
      allow(Dir).to receive(:children).and_call_original

      expect(read("vmaaaaaa")).to eq("vmaaaaaa invalid unexpected file name\n")
    end

    it "ends each line, so that an agent can't add to the next one" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}")
      write_file("vmbbbbbb", "2.jsonl", "{\"time\":2}\n")

      expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 1.jsonl {\"time\":1}\nvmbbbbbb 2.jsonl {\"time\":2}\n")
    end

    {
      "a symlink" => ["1.jsonl can't be opened: Errno::ELOOP", ->(path) { File.symlink("/etc/hosts", path) }],
      "a FIFO" => ["1.jsonl is not a regular file", ->(path) { File.mkfifo(path) }],
      "a directory" => ["1.jsonl is not a regular file", ->(path) { FileUtils.mkdir(path) }],
      "an empty file" => ["1.jsonl is empty or larger than 524288 bytes", ->(path) { File.write(path, "") }],
      "a file over the size limit" => ["1.jsonl is empty or larger than 524288 bytes", ->(path) { File.write(path, "x" * (described_class::MAX_SIZE + 1)) }],
      "a file with too many lines" => ["1.jsonl has more than 128 lines", ->(path) { File.write(path, "\n" * 129) }],
      "an unreadable file" => ["1.jsonl can't be opened: Errno::EACCES", ->(path) { File.write(path, "{}\n", perm: 0) }],
    }.each do |what, (reason, create)|
      it "reports a VM with #{what}, without following or waiting for it, and reads nothing more of the VM" do
        write_file("vmaaaaaa", "0.jsonl", "{\"time\":0}\n")
        create.call("#{root}/vmaaaaaa/1.jsonl")
        write_file("vmaaaaaa", "2.jsonl", "{\"time\":2}\n")
        write_file("vmbbbbbb", "3.jsonl", "{\"time\":3}\n")

        expect(read("vmaaaaaa", "vmbbbbbb")).to eq("vmaaaaaa 0.jsonl {\"time\":0}\nvmaaaaaa invalid #{reason}\nvmbbbbbb 3.jsonl {\"time\":3}\n")
      end
    end

    it "reports a VM with a file its agent holds a write lease on, without waiting for it" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      # Linux fails a non-blocking open of such a file, and macOS has no leases.
      expect(File).to receive(:open).with("#{root}/vmaaaaaa/1.jsonl", File::RDONLY | File::NOFOLLOW | File::NONBLOCK).and_raise(Errno::EAGAIN)

      expect(read("vmaaaaaa")).to eq("vmaaaaaa invalid 1.jsonl can't be opened: Errno::EAGAIN\n")
    end

    it "reports a VM with a file emptied while it is read" do
      write_file("vmaaaaaa", "1.jsonl", "{\"time\":1}\n")
      expect_any_instance_of(File).to receive(:read).and_return(nil)

      expect(read("vmaaaaaa")).to eq("vmaaaaaa invalid 1.jsonl was emptied while read\n")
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
    def ack(*files)
      out = StringIO.new
      collector.ack(files, out)
      out.string
    end

    it "deletes the named files" do
      write_file("vmaaaaaa", "1.jsonl", "{}\n")
      write_file("vmaaaaaa", "2.jsonl", "{}\n")

      expect(ack("vmaaaaaa 1.jsonl")).to eq("")
      expect(Dir.children("#{root}/vmaaaaaa")).to eq(["2.jsonl"])
    end

    it "skips files that went away, as their VM stopped" do
      write_file("vmaaaaaa", "1.jsonl", "{}\n")

      expect(ack("vmbbbbbb 1.jsonl", "vmaaaaaa 2.jsonl", "vmaaaaaa 1.jsonl")).to eq("")
      expect(Dir.children("#{root}/vmaaaaaa")).to eq([])
    end

    it "reports a VM with a file its agent keeps from deletion" do
      write_file("vmaaaaaa", "1.jsonl", "{}\n")
      write_file("vmbbbbbb", "2.jsonl", "{}\n")
      File.chmod(0o500, "#{root}/vmaaaaaa")

      expect(ack("vmaaaaaa 1.jsonl", "vmbbbbbb 2.jsonl")).to eq("vmaaaaaa invalid 1.jsonl can't be deleted: Errno::EACCES\n")
      expect(Dir.children("#{root}/vmbbbbbb")).to eq([])
    ensure
      File.chmod(0o700, "#{root}/vmaaaaaa")
    end

    it "rejects an invalid file name" do
      expect { ack("vmaaaaaa ../x.jsonl") }.to raise_error(RuntimeError, "invalid file name: \"../x.jsonl\"")
    end
  end
end

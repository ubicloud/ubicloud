# frozen_string_literal: true

require_relative "../../common/lib/runner_metrics_entry"

# Reads and deletes the files runner metrics agents write. Each agent writes
# into its VM's directory under ROOT, which is removed when the agent stops, so
# files can go away at any time. A compromised agent controls everything in its
# directory, so reads are bounded and never follow or wait for what is there.
class RunnerMetricsCollector
  ROOT = "/run/runner-metrics"
  VM_NAME = /\Avm[0-9a-z]{6}\z/
  FILE_NAME = /\A\d{1,3}\.jsonl\z/
  # A file has at most a ring's entries, a line each. The size also limits how
  # much of a VM's files a read returns.
  MAX_SIZE = RunnerMetricsEntry::RING_SIZE
  MAX_LINES = RunnerMetricsEntry::SLOTS

  def initialize(root = ROOT)
    @root = root
  end

  # Writes a "<vm> <file> <json>" line per entry to out, "<vm> <file> " for a
  # file an agent wouldn't write, and "<vm>" for a VM without a running agent.
  def read(vm_names, out)
    vm_names.each do |vm_name|
      dir = vm_dir(vm_name)
      files = begin
        # Binary, so that a name that isn't valid UTF-8 just doesn't match.
        Dir.children(dir, encoding: Encoding::BINARY)
      rescue Errno::ENOENT, Errno::EACCES
        # systemd removed the directory, or hasn't set its ACL yet.
        out.write("#{vm_name}\n")
        next
      end

      left = MAX_SIZE
      files.select { |file| FILE_NAME.match?(file) }.sort!.each do |file|
        content = read_file(File.join(dir, file))
        left -= content.bytesize
        # The rest is read once these are acked.
        break if left < 0

        content.each_line(chomp: true) { |line| out.write("#{vm_name} #{file} #{line}\n") }
      rescue Errno::ENOENT
        next
      end
    end
  end

  # Returns the content of a file, or an empty line if it isn't one an agent
  # writes.
  def read_file(path)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      next "\n" unless f.stat.file? && f.size.between?(1, MAX_SIZE)

      content = f.read(MAX_SIZE)
      (content && content.count("\n") <= MAX_LINES) ? content : "\n"
    end
  # ELOOP: a symlink. ENXIO: a socket. EAGAIN: an agent holds a write lease.
  rescue Errno::ELOOP, Errno::EACCES, Errno::ENXIO, Errno::EAGAIN
    "\n"
  end

  # Deletes the given files, each named by "<vm> <file>".
  def ack(files)
    files.each do |vm_and_file|
      vm_name, file = vm_and_file.split(" ", 2)
      fail "invalid file name: #{file.inspect}" unless FILE_NAME.match?(file)

      File.unlink(File.join(vm_dir(vm_name), file))
    rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR, Errno::EPERM
      next
    end
  end

  def vm_dir(vm_name)
    fail "invalid VM name: #{vm_name.inspect}" unless VM_NAME.match?(vm_name)

    File.join(@root, vm_name)
  end
end

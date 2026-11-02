# frozen_string_literal: true

require_relative "../../common/lib/runner_metrics_entry"

# Reads and deletes the files runner metrics agents write. Each agent writes
# into its VM's directory under ROOT, which is removed when the agent stops, so
# files can go away at any time. A compromised agent controls everything in its
# directory, so reads are bounded and never follow or wait for what is there.
class RunnerMetricsCollector
  # Something in a VM's directory that its agent wouldn't write.
  class Invalid < StandardError; end

  ROOT = "/run/runner-metrics"
  VM_NAME = /\Avm[0-9a-z]{6}\z/
  FILE_NAME = /\A\d{1,3}\.jsonl\z/
  # An agent writes each file under this name, then renames it.
  TMP_FILE_NAME = /\A\d{1,3}\.jsonl\.tmp\z/
  # A file has at most a ring's entries, a line each. The size also limits how
  # much of a VM's files a read returns.
  MAX_SIZE = RunnerMetricsEntry::RING_SIZE
  MAX_LINES = RunnerMetricsEntry::SLOTS

  def initialize(root = ROOT)
    @root = root
  end

  # Writes a "<vm> <file> <json>" line per entry to out, "<vm>" for a VM
  # without a running agent, and then "<vm> invalid <reason>" for a VM with
  # something its agent wouldn't write.
  def read(vm_names, out)
    vm_names.each do |vm_name|
      dir = vm_dir(vm_name)
      files = begin
        # Binary, so that matching a name that isn't valid UTF-8 doesn't raise.
        Dir.children(dir, encoding: Encoding::BINARY)
      rescue Errno::ENOENT, Errno::EACCES
        # systemd removed the directory, or hasn't set its ACL yet.
        out.write("#{vm_name}\n")
        next
      end

      files, invalid_files = files.partition { |file| FILE_NAME.match?(file) }
      fail Invalid, "unexpected file name" unless invalid_files.all? { |file| TMP_FILE_NAME.match?(file) }

      left = MAX_SIZE
      files.sort!.each do |file|
        content = read_file(dir, file)
      rescue Errno::ENOENT
        next
      else
        left -= content.bytesize
        # The rest is read once these are acked.
        break if left < 0

        content.each_line(chomp: true) { |line| out.write("#{vm_name} #{file} #{line}\n") }
      end
    rescue Invalid => ex
      out.write("#{vm_name} invalid #{ex.message}\n")
    end
  end

  # Returns the content of a file an agent wrote, and fails for anything else.
  def read_file(dir, file)
    File.open(File.join(dir, file), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      fail Invalid, "#{file} is not a regular file" unless f.stat.file?
      fail Invalid, "#{file} is empty or larger than #{MAX_SIZE} bytes" unless f.size.between?(1, MAX_SIZE)

      content = f.read(MAX_SIZE)
      fail Invalid, "#{file} was emptied while read" unless content
      fail Invalid, "#{file} has more than #{MAX_LINES} lines" if content.count("\n") > MAX_LINES

      content
    end
  # ELOOP: a symlink. ENXIO: a socket. EAGAIN: an agent holds a write lease.
  rescue Errno::ELOOP, Errno::EACCES, Errno::ENXIO, Errno::EAGAIN => ex
    raise Invalid, "#{file} can't be opened: #{ex.class}"
  end

  # Deletes the given files, each named by "<vm> <file>", and writes
  # "<vm> invalid <reason>" to out for a file an agent keeps from deletion.
  def ack(files, out)
    files.each do |vm_and_file|
      vm_name, file = vm_and_file.split(" ", 2)
      fail "invalid file name: #{file.inspect}" unless FILE_NAME.match?(file)

      File.unlink(File.join(vm_dir(vm_name), file))
    # systemd removed the directory, as the VM stopped.
    rescue Errno::ENOENT
      next
    rescue Errno::EACCES, Errno::EPERM, Errno::EISDIR => ex
      out.write("#{vm_name} invalid #{file} can't be deleted: #{ex.class}\n")
    end
  end

  def vm_dir(vm_name)
    fail "invalid VM name: #{vm_name.inspect}" unless VM_NAME.match?(vm_name)

    File.join(@root, vm_name)
  end
end

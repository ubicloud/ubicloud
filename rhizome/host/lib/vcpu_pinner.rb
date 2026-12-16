# frozen_string_literal: true

require_relative "../../common/lib/util"

class VcpuPinner
  VCPU_THREAD_RE = %r{\ACPU ([0-9]+)/KVM\z}

  def initialize(vm_name, cpus)
    fail "invalid vm name: #{vm_name}" unless /\Avm[0-9a-z]{6}\z/.match?(vm_name)
    fail "invalid cpu list: #{cpus}" unless /\A[0-9]+(,[0-9]+)*\z/.match?(cpus.to_s)

    @vm_name = vm_name
    @cpus = cpus.split(",").map(&:to_i)
  end

  def pin
    vcpus = wait_for_vcpus
    fail "#{@vm_name} has #{vcpus.size} vCPUs, expected #{@cpus.size}" unless vcpus.size == @cpus.size

    vcpus.each do |index, tid|
      r "taskset", "-pc", @cpus.fetch(index).to_s, tid.to_s
    end
  end

  def wait_for_vcpus
    loop do
      vcpus = vcpu_threads(main_pid)
      return vcpus if vcpus.size >= @cpus.size

      sleep 1
    end
  end

  def main_pid
    r("systemctl", "show", "-p", "MainPID", "--value", "#{@vm_name}.service").strip.to_i
  end

  def vcpu_threads(pid)
    Dir.glob("/proc/#{pid}/task/*").filter_map do |task|
      index = File.read(File.join(task, "comm")).chomp[VCPU_THREAD_RE, 1]
      [Integer(index, 10), File.basename(task).to_i] if index
    rescue Errno::ENOENT
      nil
    end.to_h
  end
end

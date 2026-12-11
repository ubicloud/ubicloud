# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "qmp"
require_relative "vm_path"

class VcpuPinner
  def initialize(vm_name, cpus)
    fail "invalid vm name: #{vm_name}" unless /\Avm[0-9a-z]{6}\z/.match?(vm_name)
    fail "invalid cpu list: #{cpus}" unless /\A[0-9]+(,[0-9]+)*\z/.match?(cpus.to_s)

    @vm_name = vm_name
    @cpus = cpus.split(",").map(&:to_i)
  end

  def qmp
    @qmp ||= Qmp.new(VmPath.new(@vm_name).qmp_sock)
  end

  def pin
    vcpus = wait_for_vcpus
    fail "#{@vm_name} has #{vcpus.size} vCPUs, expected #{@cpus.size}" unless vcpus.size == @cpus.size

    vcpus.each do |vcpu|
      r "taskset", "-pc", @cpus.fetch(vcpu.fetch("cpu-index")).to_s, vcpu.fetch("thread-id").to_s
    end
  end

  def wait_for_vcpus
    loop do
      return qmp.query_cpus_fast
    rescue Qmp::Error, SystemCallError
      sleep 1
    end
  end
end

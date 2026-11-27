# frozen_string_literal: true

# Experiment: build one extra template beside the base one and wait for it.
require "./loader"
root_image, memory_mib = ARGV[0], Integer(ARGV[1])
base = EmberTemplate.first(state: "ready", memory_mib: 384, root_image: "postgres-cell-root-18-20260925.1.0")
t = Prog::Ember::TemplateNexus.assemble(location_id: base.location_id, cpu_signature: base.cpu_signature,
  data_image: base.data_image, workload: base.workload, version: base.version, arch: base.arch, vcpus: base.vcpus,
  root_image:, memory_mib:)
started = Time.now
sleep 10 while t.reload.state == "building" && Time.now - started < 1200
puts "#{t.ubid} #{memory_mib} MiB #{root_image}: #{t.state} after #{(Time.now - started).round}s"

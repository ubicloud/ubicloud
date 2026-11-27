# frozen_string_literal: true

# Experiment: make one template the only ready one; the other experiment
# templates and the base are set aside (retired) until switched back.
require "./loader"
ids = %w[ctavtt4pyvp62nefwc5m9pk4ma ctjh53tyhx8p7m5vgeppbmwaep cth7vybyxz1e2qw1cpcvh5r1yx ctkebtx2a3yp0hcvq5wnc6ar95 ctzabc8qm92p1naak96ty9hkj0]
chosen = ARGV.fetch(0)
ids.each { |u| EmberTemplate[UBID.to_uuid(u)].update(state: (u == chosen) ? "ready" : "retired") }
t = EmberTemplate[UBID.to_uuid(chosen)]
puts "using #{t.ubid}: #{t.memory_mib} MiB #{t.root_image}"

# frozen_string_literal: true

# Builds a template memory snapshot on every host that can use it.
#
# A template is immutable and keyed by everything that has to match for a
# restore to work, so a new image or hypervisor version produces a new template
# rather than mutating one. The old template is retired once no ember needs
# it, which is why retirement is a separate label rather than part of the
# build.
class Prog::Ember::TemplateNexus < Prog::Base
  subject_is :ember_template

  BUILD_POLL_SECONDS = 15
  WAIT_SECONDS = 120
  START_BATCH = 4

  def self.assemble(location_id:, restore_signature:, root_image:, data_image:,
    workload:, version:, arch: "x64", memory_mib: nil, vcpus: 1)
    unless restore_signature.end_with?("/#{Config.ember_ch_version}")
      fail "restore signature #{restore_signature} is not for cloud-hypervisor #{Config.ember_ch_version}"
    end

    DB.transaction do
      template = EmberTemplate.create(
        location_id:, restore_signature:, root_image:, data_image:,
        workload:, version:, arch:, vcpus:,
        ch_version: Config.ember_ch_version,
        memory_mib: memory_mib || Config.ember_default_memory_mib,
        state: "building",
      )
      Strand.create_with_id(template, prog: "Ember::TemplateNexus", label: "start")
      template
    end
  end

  def before_run
    when_destroy_set? do
      hop_destroy unless strand.label == "destroy"
    end

    when_retire_set? do
      decr_retire
      ember_template.update(state: "retired")
    end
  end

  label def start
    register_deadline("wait", 60 * 60, message: "finish building")
    hop_build
  end

  label def build
    start_builds

    # No host can build it yet; one will appear.
    nap 60 if ember_template.ember_template_hosts_dataset.empty?
    hop_wait_builds
  end

  label def wait_builds
    start_builds

    building.eager(vm_host: :sshable).all.each do |row|
      status = begin
        VmHostEmber.new(row.vm_host).cmd_json("sudo host/bin/ember template-status :template", template: ember_template.ubid)
      rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
        Clog.emit("template build poll failed", {template: ember_template.ubid, host: row.vm_host.ubid, error: e.message})
        next
      end

      case status["state"]
      when "building"
        nil
      when "ready"
        row.update(state: "ready")
      when "absent"
        ask_to_build(row.vm_host)
      else
        Clog.emit("template build failed", {template: ember_template.ubid, host: row.vm_host.ubid, status:})
        row.update(state: "failed")
      end
    end

    # One host is enough to start placing embers on; the rest join as they
    # finish.
    rows = ember_template.ember_template_hosts_dataset
    if %w[building failed].include?(ember_template.state) && !rows.where(state: "ready").empty?
      ember_template.update(state: "ready")
    elsif ember_template.state == "building" && rows.exclude(state: "failed").empty?
      ember_template.update(state: "failed")
    end

    hop_wait if building.empty?
    nap BUILD_POLL_SECONDS
  end

  label def wait
    # A host added later, or one that never got to try, still needs its own.
    hop_build unless hosts_without_copy.empty?

    nap WAIT_SECONDS
  end

  # A host's row goes only once its copy is gone, so a host that cannot be
  # reached keeps the template until it can. A host that is destroyed takes
  # its rows with it.
  label def destroy
    decr_destroy

    ember_template.ember_template_hosts_dataset.eager(vm_host: :sshable).all.each do |row|
      VmHostEmber.new(row.vm_host).cmd_json("sudo host/bin/ember delete-template :template", template: ember_template.ubid)
      row.destroy
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
      Clog.emit("template delete failed", {template: ember_template.ubid, host: row.vm_host.ubid, error: e.message})
    end

    nap 60 unless ember_template.ember_template_hosts_dataset.empty?
    ember_template.destroy
    pop "ember template destroyed"
  end

  # Every host that could place embers from this template builds its own
  # copy. A host's row is written before the host is asked, so a build whose
  # answer was lost is still tracked: polling finds out what happened, and
  # asks again if the host never got the request. A few hosts are asked per
  # pass, so a slow fleet does not hold up the strand.
  def start_builds
    hosts_without_copy.limit(START_BATCH).eager(:sshable).all.each do |host|
      EmberTemplateHost.create(ember_template_id: ember_template.id, vm_host_id: host.id)
      ask_to_build(host)
    end
  end

  def ask_to_build(host)
    VmHostEmber.new(host).cmd_json("sudo host/bin/ember build-template :template", template: ember_template.ubid, stdin: build_payload)
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
    Clog.emit("template build failed to start", {template: ember_template.ubid, host: host.ubid, error: e.message})
  end

  # Hosts that could build this template, same location, architecture and
  # CPU class, and have not been asked yet. A retired template gets no new
  # copies.
  def hosts_without_copy
    return VmHost.where(false) if ember_template.state == "retired"

    VmHost.where(accepts_embers: true, location_id: ember_template.location_id, arch: ember_template.arch,
      ember_restore_signature: ember_template.restore_signature)
      .exclude(id: ember_template.ember_template_hosts_dataset.select(:vm_host_id))
  end

  def building
    ember_template.ember_template_hosts_dataset.where(state: "building")
  end

  def build_payload
    {
      "root_image" => ember_template.root_image,
      "data_image" => ember_template.data_image,
      "memory_mib" => ember_template.memory_mib,
      "vcpus" => ember_template.vcpus,
      "ch_version" => ember_template.ch_version,
    }
  end
end

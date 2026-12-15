# frozen_string_literal: true

# Storage auto-scale for PostgresResource: watching disk usage, picking the
# next size, applying it, and the warning, started and canceled emails.
module PostgresStorageAutoScale
  def handle_storage_auto_scale
    begin
      disk_usage_percent = representative_server.disk_usage_percent
    rescue
      Clog.emit("Failed to check disk usage for #{ubid}, skipping storage auto-scale check", representative_server)
      return
    end

    # Clear semaphores only when usage drops at least 5% below threshold to avoid spurious emails
    [90, 85, 80].each {
      send("decr_storage_auto_scale_action_performed_#{it}") if disk_usage_percent <= it - 5
    }

    if disk_usage_percent <= 75
      Page.from_tag_parts("PGStorageAutoScaleMaxSize", id)&.incr_resolve
      Page.from_tag_parts("PGStorageAutoScaleQuotaInsufficient", id)&.incr_resolve
      Page.from_tag_parts("PGStorageAutoScaleCanceled", id)&.incr_resolve
      decr_storage_auto_scale_canceled
    end

    return if disk_usage_percent < 80
    return if disk_usage_percent < 85 && storage_auto_scale_action_performed_80_set?
    return if disk_usage_percent < 90 && storage_auto_scale_action_performed_85_set?
    return if storage_auto_scale_action_performed_90_set?

    return if storage_auto_scale_in_progress?

    next_option = next_storage_auto_scale_option
    extra_email_content = storage_auto_scale_extra_email_content(next_option, disk_usage_percent)

    [90, 85, 80].each {
      send("incr_storage_auto_scale_action_performed_#{it}") if disk_usage_percent >= it && !send("storage_auto_scale_action_performed_#{it}_set?")
    }

    if disk_usage_percent < 90
      send_storage_auto_scale_warning_notification(disk_usage_percent, next_option, extra_email_content)
    else
      apply_storage_auto_scale(next_option) if next_option && !storage_auto_scale_canceled_set?
      send_storage_auto_scale_started_notification(disk_usage_percent, next_option, extra_email_content)
    end
  end

  # data_volume_size_gib being bigger than representative server's storage
  # size means storage auto-scale is in progress, so we should not trigger
  # another auto-scale or send warning emails.
  def storage_auto_scale_in_progress?
    representative_server.storage_size_gib < data_volume_size_gib
  end

  def storage_auto_scale_extra_email_content(next_option, disk_usage_percent)
    if storage_auto_scale_canceled_set?
      :canceled_previously
    elsif next_option.nil?
      page_storage_auto_scale_blocked("PGStorageAutoScaleMaxSize", "No further auto-scaling possible.", disk_usage_percent)
      :at_max_size
    elsif !project.quota_available?("PostgresVCpu", vcpu_delta(next_option))
      page_storage_auto_scale_blocked("PGStorageAutoScaleQuotaInsufficient", "Quota insufficient for auto-scale.", disk_usage_percent)
      :quota_insufficient
    end
  end

  def page_storage_auto_scale_blocked(tag, reason, disk_usage_percent)
    Prog::PageNexus.assemble("#{ubid} high disk usage #{disk_usage_percent}%. #{reason}", [tag, id], ubid, resource_id: id, severity: "info")
  end

  def apply_storage_auto_scale(next_option)
    update_target_sizes_with_replicas(target_vm_size: next_option["size"], target_storage_size_gib: next_option["storage_size"])
  end

  def next_storage_auto_scale_option
    option_tree, parents = PostgresResource.generate_postgres_options(project, location:)
    all_storage_size_options = OptionTreeGenerator.generate_allowed_options("storage_size", option_tree, parents)

    current_vm_size = Option::POSTGRES_SIZE_OPTIONS[vm_size]
    vcpu_count = current_vm_size.vcpu_count
    family = current_vm_size.family
    allowed_families = [family]
    allowed_families << "standard" if family == "hobby"

    all_storage_size_options.select { allowed_families.include?(it["family"]) && Option::POSTGRES_SIZE_OPTIONS[it["size"]].vcpu_count >= vcpu_count && it["storage_size"] > representative_server.storage_size_gib }
      .min_by { [Option::POSTGRES_SIZE_OPTIONS[it["size"]].vcpu_count, it["storage_size"]] }
  end

  def vcpu_delta(target_option)
    current_vcpu = Option::POSTGRES_SIZE_OPTIONS[vm_size].vcpu_count
    new_vcpu = Option::POSTGRES_SIZE_OPTIONS[target_option["size"]].vcpu_count
    vcpu_delta = new_vcpu - current_vcpu

    total_server_count = target_server_count + read_replicas.sum(&:target_server_count)
    vcpu_delta * total_server_count
  end

  def storage_auto_scale_lock_key
    Digest::SHA2.digest(id).unpack1("q>").abs
  end

  def can_cancel_storage_auto_scale?
    return false if storage_auto_scale_canceled_set? || storage_auto_scale_not_cancellable_set? || !storage_auto_scale_action_performed_90_set?

    converge_strand = strand.children_dataset.first(prog: "Postgres::ConvergePostgresResource")
    return false unless converge_strand

    ["start", "provision_servers", "wait_servers_to_be_ready", "wait_for_maintenance_window"].include?(converge_strand.label)
  end

  def cancel_storage_auto_scale
    DB.transaction do
      # Try to acquire advisory lock to prevent race with failover
      unless DB.get(Sequel.function(:pg_try_advisory_xact_lock, storage_auto_scale_lock_key))
        return false
      end

      return false unless can_cancel_storage_auto_scale?

      current_storage_size_gib = representative_server.storage_size_gib
      update_target_sizes_with_replicas(target_vm_size: vm_size, target_storage_size_gib: current_storage_size_gib)

      incr_storage_auto_scale_canceled

      Prog::PageNexus.assemble("#{ubid} storage auto-scale canceled by user", ["PGStorageAutoScaleCanceled", id], ubid, resource_id: id, severity: "info")

      send_storage_auto_scale_canceled_notification

      true
    end
  end

  def send_storage_auto_scale_warning_notification(usage_percent, next_option, extra_content)
    body = [
      "Your PostgreSQL database '#{name}' (#{ubid}) has reached #{usage_percent}% disk usage.",
      "You are currently using #{storage_size_gib * usage_percent / 100} of #{storage_size_gib} GB of storage.",
    ]

    if [:canceled_previously, :at_max_size, :quota_insufficient].include?(extra_content)
      body << "Automated disk scaling is normally triggered when disk usage exceeds 90%."
      body << if extra_content == :canceled_previously
        "However, you previously canceled auto-scaling, so auto-scaling will stay deactivated until disk usage drops below 80%."
      elsif extra_content == :at_max_size
        "However, your database has already reached the maximum available storage size, so auto-scaling cannot proceed."
      else
        "However, your project does not have sufficient quota, so auto-scaling cannot proceed."
      end
      body << "Please free up disk space or contact support for assistance."
    else
      body.concat(storage_auto_scale_warning_plan(next_option))
    end

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Storage Warning: #{name} at #{usage_percent}% capacity",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  def send_storage_auto_scale_started_notification(usage_percent, next_option, extra_content)
    body = [
      "Your PostgreSQL database '#{name}' (#{ubid}) has reached #{usage_percent}% disk usage.",
      "You are currently using #{storage_size_gib * usage_percent / 100} of #{storage_size_gib} GB of storage.",
    ]

    if [:canceled_previously, :at_max_size, :quota_insufficient].include?(extra_content)
      body << "Auto-scaling would normally begin at this threshold."
      body << if extra_content == :canceled_previously
        "However, you previously canceled auto-scaling, so auto-scaling will stay deactivated until disk usage drops below 80%."
      elsif extra_content == :at_max_size
        "However, your database has already reached the maximum available storage size."
      else
        "However, your project does not have sufficient quota."
      end
      body << "Immediate action required. Please free up disk space or contact support."
    else
      body.concat(storage_auto_scale_started_plan(next_option))
    end

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Auto-Scaling: #{name}",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end

  # What the warning email says will happen at 90%.
  def storage_auto_scale_warning_plan(next_option)
    plan = ["When disk usage reaches 90%, storage will be automatically increased to #{next_option["storage_size"]} GB."]
    if next_option["size"] != vm_size
      plan << "Since your current instance size does not support the new storage size, the instance will also be upgraded from #{vm_size} to #{next_option["size"]}."
    end
    plan << "Disk scaling requires a cutover to a new server, which will result in a short downtime, typically less than a minute. The scaling operation will be triggered automatically once disk usage reaches 90%."
    plan << "If you wish to scale sooner or have any questions, please contact support."
    plan << "Your database also has read replica(s), which will be scaled alongside the primary instance." if read_replicas.any?
    plan
  end

  # What the started email says is happening.
  def storage_auto_scale_started_plan(next_option)
    plan = ["Auto-scaling has been initiated. Storage is being increased from #{storage_size_gib} GB to #{next_option["storage_size"]} GB."]
    if next_option["size"] != vm_size
      plan << "Also, the instance is being upgraded from #{vm_size} to #{next_option["size"]}."
    end

    plan << "We are currently preparing a new server with increased storage. The preparation time depends on the size of your database, and you may continue using the database as usual during this process."
    plan << "Once the new server is ready, we will automatically cut over to it. If you have a maintenance window configured, the cutover will be scheduled accordingly. The expected downtime is typically less than one minute."
    plan << "If this is not a good time for the cutover, you can cancel the auto-scaling before the new server is ready. Please go to the database's settings page to cancel if needed."

    plan << "Your database also has read replica(s), which will be scaled alongside the primary instance." if read_replicas.any?
    plan
  end

  def send_storage_auto_scale_canceled_notification
    body = [
      "Auto-scaling for your PostgreSQL database '#{name}' (#{ubid}) has been canceled as requested.",
      "Automatic scale-up will not be re-triggered until disk usage drops below 80% and rises again.",
      "The target configuration has been reset to the current values:",
      "Storage: #{representative_server.storage_size_gib} GB",
      "Instance size: #{vm_size}",
      "Please note that if disk usage reaches to 100%, database would become unavailable.",
      "We recommend freeing up disk space or contacting support to discuss other options.",
    ]

    Util.send_email(
      accounts_with_access,
      "PostgreSQL Auto-Scaling Canceled: #{name}",
      bcc: Config.postgres_notification_email,
      greeting: "Hello,",
      body:,
      button_title: "View Database",
      button_link: "#{Config.base_url}#{project.path}#{path}",
    )
  end
end

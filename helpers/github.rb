# frozen_string_literal: true

class Clover
  def format_time_diff(start_time, end_time)
    diff = (end_time - start_time).to_i
    h, diff = diff.divmod(3600)
    m, s = diff.divmod(60)

    result = []
    result << "#{h}h" if h > 0
    result << "#{m}m" if m > 0
    result << "#{s}s" if s > 0
    result.empty? ? "0s" : result.join(" ")
  end

  # Returns the status text, the status kind (used for the badge and icon
  # colors, see .badge and .status-icon in assets/css/app.css), and the icon name.
  def github_workflow_run_status_label(run)
    if run.status == "completed"
      case run.conclusion
      when "success"
        ["Success", "success", "hero-check-circle-mini"]
      when "failure", "timed_out", "startup_failure"
        [run.conclusion.tr("_", " ").capitalize, "danger", "hero-x-circle-mini"]
      when "action_required"
        ["Action required", "warning", "hero-exclamation-circle-mini"]
      when nil
        ["Completed", nil, "hero-minus-circle-mini"]
      else
        [run.conclusion.tr("_", " ").capitalize, nil, "hero-minus-circle-mini"]
      end
    elsif run.status == "in_progress"
      ["In progress", "info", "spinner"]
    else
      [run.status.tr("_", " ").capitalize, "warning", "hero-clock-mini"]
    end
  end

  def load_github_repository_filter
    @repositories = @installation.repositories_dataset.with_runners.reverse(:last_job_at).select(:id, :name).all
    if (repository_id = typecast_params.ubid_uuid("repository"))
      @repository = @installation.repositories_dataset.with_pk(repository_id)
      check_found_object(@repository)
    end
  end

  def redirect_to_github_caches
    repository_id = typecast_params.ubid_uuid("repository")
    request.redirect @installation, "/cache#{"?repository=#{UBID.to_ubid(repository_id)}" if repository_id}"
  end
end

# frozen_string_literal: true

class Clover
  def usage_alert_response(ua)
    {id: ua.ubid, name: ua.name, limit: ua.limit, email: ua.user.email}
  end

  def spending_cutoff_response
    {
      limit: @project.usage_alerts_dataset.where(cutoff: true).get(:limit),
      cutoff_at: @project.cutoff? ? @project.cutoff_at.utc.iso8601 : nil,
    }
  end

  def update_spending_cutoff(limit)
    DB.transaction do
      ua = @project.usage_alerts_dataset.for_update.first(cutoff: true) || UsageAlert.new(project_id: @project.id, cutoff: true)
      ua.set(user_id: current_account_id, name: "-")
      @project.refresh
      old_limit = ua.limit
      ua.limit = limit
      is_new = ua.new?

      if limit
        if !is_new && limit > old_limit && @project.cutoff?
          now = Time.now.utc
          content = @project.current_invoice(since: Time.utc(now.year, now.month)).content
          cost = content["subtotal"] - content["discount"]
          if cost < limit
            @project.update(cutoff_at: nil)
            ua.last_triggered_at = now - 60 * 60 * 24 * 42
          end
        end

        ua.save_changes
        action = is_new ? "create" : "update"
        audit_log(ua, action)
        "#{action.capitalize}d"
      elsif !is_new
        ua.destroy
        audit_log(ua, "destroy")
        @project.update(cutoff_at: nil) if @project.cutoff?
        "Removed"
      else
        no_audit_log
        nil
      end
    end
  end
end

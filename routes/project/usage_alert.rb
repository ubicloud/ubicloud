# frozen_string_literal: true

class Clover
  hash_branch(:project_prefix, "usage-alert") do |r|
    r.web do
      authorize("Project:billing", @project)

      r.post true do
        handle_validation_failure("project/billing")
        name = typecast_params.nonempty_str("alert_name")
        Validation.validate_short_text(name, "name")
        limit = typecast_params.pos_int!("limit")

        DB.transaction do
          ua = UsageAlert.create(project_id: @project.id, user_id: current_account_id, name:, limit:)
          audit_log(ua, "create")
        end

        r.redirect billing_path
      end

      r.post "cutoff" do
        handle_validation_failure("project/billing")
        limit = typecast_params.pos_int("limit")

        notice_action = action = nil
        DB.transaction do
          ua = UsageAlert.find_or_new({project_id: @project.id, cutoff: true}, user_id: current_account_id, name: "-")
          old_limit = ua.limit
          ua.limit = limit
          is_new = ua.new?

          if limit
            if !is_new && limit > old_limit && @project.cutoff?
              now = Time.now.utc
              content = @project.current_invoice(since: Time.utc(now.year, now.month)).content
              cost = content["subtotal"] - content["discount"]
              if cost < limit
                @project.this.update(cutoff_at: nil)
                ua.last_triggered_at = now - 60 * 60 * 24 * 42
              end
            end

            ua.save_changes
            action = is_new ? "create" : "update"
            notice_action = "#{action.capitalize}d"
            audit_log(ua, action)
          elsif !is_new
            ua.destroy
            action = "destroy"
            notice_action = "Removed"
            audit_log(ua, action)
            @project.this.update(cutoff_at: nil) if @project.cutoff?
          else
            no_audit_log
            r.redirect billing_path
          end
        end

        flash["notice"] = "#{notice_action} spending cutoff"
        r.redirect billing_path
      end

      r.delete :ubid_uuid do |id|
        next unless (usage_alert = @project.usage_alerts_dataset[id:])

        DB.transaction do
          usage_alert.destroy
          audit_log(usage_alert, "destroy")
        end

        flash["notice"] = "Usage alert #{usage_alert.name} is deleted."
        r.redirect billing_path
      end
    end
  end
end

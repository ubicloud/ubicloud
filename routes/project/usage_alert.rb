# frozen_string_literal: true

class Clover
  hash_branch(:project_prefix, "usage-alert") do |r|
    authorize("Project:billing", @project)

    r.get api? do
      {items: @project.usage_alerts_dataset.where(cutoff: false).eager(:user).order(:name).all.map { usage_alert_response(it) }}
    end

    r.post true do
      handle_validation_failure("project/billing")
      name_field = api? ? "name" : "alert_name"
      name = typecast_params.nonempty_str!(name_field)
      Validation.validate_short_text(name, name_field)
      limit = typecast_params.pos_int!("limit")

      ua = nil
      DB.transaction do
        ua = UsageAlert.create(project_id: @project.id, user_id: current_account_id, name:, limit:)
        audit_log(ua, "create")
      end

      if api?
        usage_alert_response(ua)
      else
        r.redirect billing_path
      end
    end

    r.is "cutoff" do
      r.get api? do
        spending_cutoff_response
      end

      r.post do
        handle_validation_failure("project/billing")
        limit = web? ? typecast_params.pos_int("limit") : typecast_params.pos_int!("limit")
        notice_action = update_spending_cutoff(limit)

        if api?
          spending_cutoff_response
        else
          flash["notice"] = "#{notice_action} spending cutoff" if notice_action
          r.redirect billing_path
        end
      end

      r.delete api? do
        update_spending_cutoff(nil)
        204
      end
    end

    r.delete :ubid_uuid do |id|
      usage_alert = @project.usage_alerts_dataset.first(id:, cutoff: false)
      check_found_object(usage_alert)

      DB.transaction do
        usage_alert.destroy
        audit_log(usage_alert, "destroy")
      end

      if api?
        204
      else
        flash["notice"] = "Usage alert #{usage_alert.name} is deleted."
        r.redirect billing_path
      end
    end
  end
end

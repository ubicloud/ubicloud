# frozen_string_literal: true

# The spending cutoff form looked the row up per account, so a project can
# have several cutoff rows. The lowest limit is the one that cuts the
# project off, so keep that row and delete the rest.
Sequel.migration do
  up do
    run <<~SQL
      DELETE FROM usage_alert AS ua
      USING usage_alert AS kept
      WHERE ua.cutoff
        AND kept.cutoff
        AND kept.project_id = ua.project_id
        AND (kept."limit", kept.id) < (ua."limit", ua.id)
    SQL
  end
end

# frozen_string_literal: true

require_relative "../../model"

# What people trying Postgres embers tell us. It is kept here as well as
# sent on, so that nothing is lost when the webhook is down.
class PostgresEmberFeedback < Sequel::Model
  # How many messages an address has sent in the last hour.
  def self.recent_count_for(ip)
    where(ip: ip.to_s).where { created_at > Time.now - 3600 }.count
  end
end

# Table: postgres_ember_feedback
# Columns:
#  id         | uuid                     | PRIMARY KEY DEFAULT gen_random_uuid()
#  created_at | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  name       | text                     |
#  email      | text                     |
#  message    | text                     | NOT NULL
#  ip         | inet                     | NOT NULL
# Indexes:
#  postgres_ember_feedback_pkey | PRIMARY KEY btree (id)

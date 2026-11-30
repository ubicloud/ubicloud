# frozen_string_literal: true

require_relative "../../model"

# A malformed request from an anonymous caller: a bad name, a wrong type, a
# body that is not valid text. One or two are ordinary mistakes, but a burst
# of them in a short window is someone throwing bad input at the surface to
# see what breaks, and that earns an automatic ban.
class PostgresEmberStrike < Sequel::Model
  WINDOW_SECONDS = 600
  LIMIT = 20
  BAN_HOURS = 24

  # Records a strike against the address and answers whether it has had too
  # many within the window. Strikes older than the window are forgotten, so
  # a handful spread over an afternoon never add up to a ban.
  def self.note(ip)
    ip = ip.to_s
    where(ip:).where { created_at < Time.now - WINDOW_SECONDS }.delete(force: true)
    create(ip:)
    where(ip:).count >= LIMIT
  end
end

# Table: postgres_ember_strike
# Columns:
#  id         | uuid                     | PRIMARY KEY DEFAULT gen_random_uuid()
#  ip         | inet                     | NOT NULL
#  created_at | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
# Indexes:
#  postgres_ember_strike_pkey                | PRIMARY KEY btree (id)
#  postgres_ember_strike_ip_created_at_index | btree (ip, created_at)

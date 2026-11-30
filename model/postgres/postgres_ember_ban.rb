# frozen_string_literal: true

require_relative "../../model"

# An address, or a network, turned away from the anonymous ember surface for
# a while after it was caught misusing it. Networks are for IPv6, where one
# client moves around its /64. Bans are made and lifted by hand, from a
# console:
#
#   PostgresEmberBan.ban("203.0.113.7", hours: 24, reason: "probing feedback")
#   PostgresEmberBan.ban("2001:db8:1:2::/64", hours: 72)
#   PostgresEmberBan.lift("203.0.113.7")
class PostgresEmberBan < Sequel::Model
  unrestrict_primary_key

  MESSAGE = "We saw suspicious activity, so your access to this lab is paused for now. " \
    "If that is a mistake, please write to support@ubicloud.com."

  def self.ban(address, hours:, reason: nil)
    expires_at = Time.now + hours * 60 * 60
    dataset.insert_conflict(target: :address, update: {expires_at:, reason:})
      .insert(address: address.to_s, expires_at:, reason:)
    Clog.emit("postgres ember ban", {postgres_ember_ban: {address: address.to_s, expires_at:, reason:}})
  end

  def self.lift(address)
    where(address: address.to_s).destroy
  end

  def self.banned?(ip)
    !where(Sequel.lit("address >>= ?::inet", ip.to_s)).where { expires_at > Sequel::CURRENT_TIMESTAMP }.empty?
  end
end

# Table: postgres_ember_ban
# Columns:
#  address    | cidr                     | PRIMARY KEY
#  expires_at | timestamp with time zone | NOT NULL
#  reason     | text                     |
#  created_at | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
# Indexes:
#  postgres_ember_ban_pkey | PRIMARY KEY btree (address)

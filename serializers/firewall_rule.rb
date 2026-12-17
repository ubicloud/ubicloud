# frozen_string_literal: true

class Serializers::FirewallRule < Serializers::Base
  def self.serialize_internal(firewall_rule, options = {}.freeze)
    {
      id: firewall_rule.ubid,
      cidr: firewall_rule.cidr,
      port_range: firewall_rule.display_port_range,
      protocol: firewall_rule.protocol,
      description: firewall_rule.description || "",
    }
  end
end

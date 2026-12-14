# frozen_string_literal: true

require_relative "../../common/lib/util"
require "shellwords"

module TransientUnit
  module_function

  def start(name, text)
    begin
      r("systemctl", "reset-failed", name)
    rescue CommandFail
      nil
    end
    description, properties, command = parse(text)
    r("systemd-run", "--quiet", "--unit=#{name}", "--description=#{description}",
      *properties.flat_map { |property| ["-p", property] }, *command)
  end

  def parse(text)
    description = nil
    command = nil
    properties = []
    section = nil
    text.each_line do |line|
      line = line.strip
      next if line.empty? || line.start_with?("#", ";")
      if (header = line[/\A\[(\w+)\]\z/, 1])
        section = header
        next
      end
      next if section == "Install"
      key, value = line.split("=", 2)
      case key
      when "Description" then description = value
      when "ExecStart" then command = Shellwords.split(value)
      else properties << line
      end
    end
    [description, properties, command]
  end
end

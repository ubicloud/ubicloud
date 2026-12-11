# frozen_string_literal: true

require "json"
require "socket"

class Qmp
  class Error < StandardError; end

  def initialize(socket_path, timeout: 5, response_size_limit: 1048576)
    @socket_path = socket_path
    @timeout = timeout
    @response_size_limit = response_size_limit
  end

  def system_powerdown
    run("system_powerdown")
  end

  def query_cpus_fast
    run("query-cpus-fast")
  end

  private

  def run(command)
    UNIXSocket.open(@socket_path) do |sock|
      sock.timeout = @timeout
      @sock = sock

      greeting = read_message
      raise Error, "unexpected QMP greeting: #{greeting.inspect}" unless greeting.key?("QMP")

      execute("qmp_capabilities")
      execute(command)
    end
  rescue IO::TimeoutError
    raise Error, "QMP timed out after #{@timeout} seconds"
  end

  def execute(command)
    @sock.write(JSON.generate({execute: command}) + "\n")
    loop do
      message = read_message
      next if message.key?("event")
      raise Error, "QMP command #{command} failed: #{message["error"].inspect}" if message.key?("error")
      return message.fetch("return")
    end
  end

  def read_message
    line = @sock.gets("\n", @response_size_limit)
    unless line&.end_with?("\n")
      raise Error, "QMP response size limit exceeded" if line && line.bytesize >= @response_size_limit
      raise Error, "QMP connection closed"
    end
    JSON.parse(line)
  end
end

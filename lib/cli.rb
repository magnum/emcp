# frozen_string_literal: true

module Cli
  class Error < StandardError; end

  USAGE = <<~TEXT
    Usage:
      emcp context list
      emcp context info CONTEXT
      emcp server list
      emcp server info SERVER
      emcp server call SERVER TOOL [PARAM ...]

    CONTEXT and SERVER accept an id, an instance id (hey-12), or a unique name.
    PARAM values fill the tool parameters in schema order. name=value sets one by name.
  TEXT

  def self.call(argv, out: $stdout, err: $stderr)
    namespace, command, *rest = argv
    case namespace
    when "context"
      Context.new(command, rest, out: out).call
    when "server"
      Server.new(command, rest, out: out).call
    when nil, "help", "-h", "--help"
      out.puts USAGE
      0
    else
      err.puts "Unknown command: #{namespace}"
      err.puts USAGE
      1
    end
  rescue Error => error
    err.puts error.message
    1
  end
end

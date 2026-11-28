# frozen_string_literal: true

require "json"

module Cli
  class Server < Command
    def call
      case @command
      when "list"
        list
        0
      when "info"
        info
        0
      when "call"
        invoke
      else
        raise Error, "Unknown server command: #{@command}\n#{USAGE}"
      end
    end

    private

    def list
      rows = servers.map do |server|
        [
          server.id,
          server.activity_log_code,
          server.name,
          server.mcp_server_type.name,
          yes_no(server.active?),
          yes_no(server.allow_write?),
          server.service_state,
        ]
      end
      @out.puts table(%w[ID INSTANCE NAME TYPE ACTIVE WRITE STATE], rows)
    end

    def info
      server = find!(servers, @args.first, label: "server")
      @out.puts <<~TEXT
        id            #{server.id}
        instance      #{server.activity_log_code}
        name          #{server.name}
        type          #{server.mcp_server_type.name}
        description   #{server.description}
        active        #{yes_no(server.active?)}
        write         #{yes_no(server.allow_write?)}
        state         #{server.service_state}
        owner         #{server.user.email}
        url           #{server.mcp_url}
      TEXT
      @out.puts
      @out.puts "tools"
      server.tool_catalog.each do |tool|
        @out.puts tool[:name]
        parameters(tool).each { |line| @out.puts "  #{line}" }
      end
    end

    def parameters(tool)
      schema = tool[:input_schema] || {}
      properties = schema[:properties] || schema["properties"] || {}
      required = Array(schema[:required] || schema["required"]).map(&:to_s)
      return [ "(none)" ] if properties.empty?

      properties.map do |name, definition|
        definition = {} unless definition.is_a?(Hash)
        details = []
        type = definition[:type] || definition["type"]
        details << type if type.present?
        details << "required" if required.include?(name.to_s)
        details.empty? ? name.to_s : "#{name} (#{details.join(", ")})"
      end
    end

    def invoke
      token, tool_name, *params = @args
      raise Error, "server is required" if token.blank?
      raise Error, "tool is required" if tool_name.blank?

      server = find!(servers, token, label: "server")
      tool = server.tool_catalog.find { |entry| entry[:name] == tool_name }
      raise Error, "Unknown tool #{tool_name} on #{server.activity_log_code}" unless tool

      result = server.call_tool(tool_name, bind_arguments(tool, params))
      text = tool_text(result)
      @out.puts text
      tool_failed?(result, text) ? 1 : 0
    rescue Error
      raise
    rescue StandardError => error
      raise Error, error.message
    end

    def bind_arguments(tool, params)
      properties = property_map(tool)
      names = properties.keys
      required = required_names(tool)
      assigned = {}

      params.each do |param|
        if (match = param.match(/\A([A-Za-z_][\w]*)=(.*)\z/)) && names.include?(match[1])
          assigned[match[1]] = coerce(properties[match[1]], match[2])
        else
          name = names.find { |candidate| !assigned.key?(candidate) }
          raise Error, "Too many arguments for #{tool[:name]}" unless name

          assigned[name] = coerce(properties[name], param)
        end
      end

      missing = required - assigned.keys
      raise Error, "Missing #{missing.join(", ")} for #{tool[:name]}" if missing.any?

      assigned
    end

    def property_map(tool)
      schema = tool[:input_schema] || {}
      properties = schema[:properties] || schema["properties"] || {}
      properties.each_with_object({}) do |(name, definition), map|
        map[name.to_s] = definition
      end
    end

    def required_names(tool)
      schema = tool[:input_schema] || {}
      Array(schema[:required] || schema["required"]).map(&:to_s)
    end

    def coerce(definition, raw)
      definition = {} unless definition.is_a?(Hash)
      type = (definition[:type] || definition["type"]).to_s
      case type
      when "integer" then Integer(raw)
      when "number" then Float(raw)
      when "boolean" then boolean_value(raw)
      when "array" then array_value(raw)
      when "object" then object_value(raw)
      else raw
      end
    rescue ArgumentError
      raise Error, "Invalid #{type} value #{raw}"
    end

    def boolean_value(raw)
      case raw
      when "true" then true
      when "false" then false
      else raise Error, "Expected true or false, got #{raw}"
      end
    end

    def array_value(raw)
      parsed = json_value(raw)
      return parsed if parsed.is_a?(Array)

      raw.split(",").map(&:strip)
    end

    def object_value(raw)
      parsed = json_value(raw)
      return parsed if parsed.is_a?(Hash)

      raise Error, "Expected a JSON object, got #{raw}"
    end

    def json_value(raw)
      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def tool_text(result)
      return result.to_s unless result.respond_to?(:content)

      first = Array(result.content).first
      case first
      when Hash then (first[:text] || first["text"]).to_s
      else first.to_s
      end
    end

    def tool_failed?(result, text)
      (result.respond_to?(:error?) && result.error?) || text.start_with?("ERROR:")
    end

    def servers
      McpServer.proxyable.includes(:user, :mcp_server_type).order(:ord, :name)
    end
  end
end

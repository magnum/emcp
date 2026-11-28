# frozen_string_literal: true

module Cli
  class Context < Command
    def call
      case @command
      when "list" then list
      when "info" then info
      else
        raise Error, "Unknown context command: #{@command}\n#{USAGE}"
      end
      0
    end

    private

    def list
      rows = contexts.map do |context|
        [
          context.id,
          context.activity_log_code,
          context.name,
          yes_no(context.active?),
          context.context_memberships.size,
          context.service_state,
        ]
      end
      @out.puts table(%w[ID INSTANCE NAME ACTIVE SERVERS STATE], rows)
    end

    def info
      context = find!(contexts, @args.first, label: "context")
      @out.puts <<~TEXT
        id            #{context.id}
        instance      #{context.activity_log_code}
        name          #{context.name}
        description   #{context.description}
        active        #{yes_no(context.active?)}
        state         #{context.service_state}
        owner         #{context.user.email}
        url           #{context.mcp_url}
      TEXT
      memberships = context.context_memberships.includes(mcp_server: :mcp_server_type).order(:id)
      rows = memberships.map do |membership|
        server = membership.mcp_server
        [
          server.id,
          server.activity_log_code,
          server.name,
          server.mcp_server_type.name,
          yes_no(server.active?),
          membership.active? ? "active" : "paused",
        ]
      end
      @out.puts
      @out.puts "servers"
      @out.puts table(%w[ID INSTANCE NAME TYPE ACTIVE MEMBERSHIP], rows)
    end

    def contexts
      McpServer.contexts.includes(:user, :mcp_server_type, :context_memberships).order(:ord, :name)
    end
  end
end

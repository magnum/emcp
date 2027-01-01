# frozen_string_literal: true

module Emcp
  module Servers
    module Generic
      # MCP::Client::HTTP expects notifications to return HTTP 202 with an empty body.
      # Some Streamable HTTP servers (stateless Express proxies) always reply with
      # text/event-stream and never send Mcp-Session-Id. Treat a notification that
      # produced no JSON-RPC result/error as acknowledged so initialize can finish.
      class StreamableHttpTransport < MCP::Client::HTTP
        private

        def resolve_response_body(stream, response, method, params)
          super
        rescue MCP::Client::RequestHandlerError => e
          raise unless notification_method?(method) && lenient_notification_failure?(e)

          nil
        end

        def notification_method?(method)
          method.to_s.start_with?("notifications/")
        end

        def lenient_notification_failure?(error)
          message = error.message.to_s
          message.include?("No valid JSON-RPC response found in SSE stream") ||
            message.include?("Unsupported Content-Type") ||
            message.include?("Failed to parse JSON response")
        end
      end
    end
  end
end

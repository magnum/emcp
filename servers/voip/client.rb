# frozen_string_literal: true

module Emcp
  module Servers
    module Voip
      # Talks to the bridge only through the outbound WebSocket held by BridgeRegistry.
      # There is no HTTP API on the bridge for emcp to call.
      class Client
        class Error < StandardError; end

        CALL_ID = /\Ac-[0-9a-f]{32}\z/

        def initialize(server)
          @server = server
        end

        def list_calls(active_only:, limit:)
          BridgeRegistry.list(@server.id, active_only:, limit:)
        end

        def call_status(call_id)
          raise Error, "call_id non valido" unless call_id.to_s.match?(CALL_ID)

          BridgeRegistry.status(@server.id, call_id)
        end

        def command(op, args)
          BridgeRegistry.command!(@server.id, op, args)
        end
      end
    end
  end
end

require_relative "bridge_registry"

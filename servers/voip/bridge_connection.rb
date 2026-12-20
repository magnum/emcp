# frozen_string_literal: true

require "json"
require "websocket/driver"

module Emcp
  module Servers
    module Voip
      # Rack hijack upgrade for the bridge. This is not an Action Cable channel:
      # the Go process on the PBX is the client and keeps the socket open.
      class BridgeConnection
        def self.open(io:, env:, server:)
          adapter = Adapter.new(io, env)
          driver = WebSocket::Driver.rack(adapter, driver_options(env, server))
          connection = new(server, driver, io)
          driver.on(:message) { |event| connection.receive(event.data) }
          driver.on(:close) { connection.finish }
          driver.on(:error) { connection.finish }
          driver.on(:open) do
            BridgeRegistry.attach(server.id, connection)
            server.record_bridge_observation!
            connection.write(server.policy_snapshot)
          end
          driver.start
          connection.listen
          connection
        end

        def self.driver_options(env, server)
          options = { max_length: Server::MAX_EVENT_BYTES }
          offered = env["HTTP_SEC_WEBSOCKET_PROTOCOL"].to_s.split(/\s*,\s*/)
          match = offered.find do |item|
            item.start_with?("emcp-voip.") && server.bridge_token_match?(item.delete_prefix("emcp-voip."))
          end
          options[:protocols] = [ match ] if match
          options
        end

        def initialize(server, driver, io)
          @server = server
          @driver = driver
          @io = io
          @write_mutex = Mutex.new
          @finish_mutex = Mutex.new
          @finished = false
        end

        def write(payload)
          @write_mutex.synchronize do
            raise IOError, "closed" if @finished

            @driver.text(JSON.generate(payload))
          end
        rescue IOError, SystemCallError
          finish
          raise Client::Error, "bridge_disconnected"
        end

        def close
          @write_mutex.synchronize { @driver.close rescue nil }
          @io.close rescue nil
        end

        def receive(data)
          message = JSON.parse(data.to_s)
          return unless message.is_a?(Hash)

          case message["type"]
          when "hello"
            BridgeRegistry.hello(@server.id, message["activeCalls"])
            @server.record_bridge_observation!
          when "ping"
            BridgeRegistry.heartbeat(@server.id)
            @server.record_bridge_observation!
            write({ "type" => "pong", "ts" => message["ts"] })
          when "ack"
            BridgeRegistry.acknowledge(message)
          when "event"
            result = BridgeRegistry.accept_event(@server.id, message)
            begin
              EventRelay.deliver(@server, message) if result["ok"]
            rescue StandardError
              nil
            end
            write({ "type" => "ack", "eventId" => message["eventId"], "ok" => result["ok"], "error" => result["error"] }.compact)
          when "inbound_query"
            write(inbound_policy(message))
          end
        rescue JSON::ParserError, Client::Error
          nil
        end

        def listen
          Thread.new do
            Thread.current.report_on_exception = false
            loop { @driver.parse(@io.readpartial(4096)) }
          rescue EOFError, IOError, SystemCallError
            nil
          ensure
            finish
          end
        end

        def finish
          @finish_mutex.synchronize do
            return if @finished

            @finished = true
          end
          BridgeRegistry.detach(@server.id, self)
          @server.record_bridge_observation!
          @io.close rescue nil
        end

        private

        # Phase 3 answers from the cached policy. Until then a query gets the
        # restrictive default so the bridge does not wait on this socket.
        def inbound_policy(message)
          {
            "type" => "inbound_policy",
            "callId" => message["callId"],
            "allow" => false,
            "require_pin" => false,
            "persona" => "segreteria"
          }
        end

        class Adapter
          attr_reader :env, :url

          def initialize(io, env)
            @io = io
            @env = env
            scheme = env["rack.url_scheme"] == "https" ? "wss" : "ws"
            path = env["REQUEST_URI"].presence || env["PATH_INFO"].to_s
            @url = "#{scheme}://#{env["HTTP_HOST"]}#{path}"
          end

          def write(data)
            @io.write(data)
          end
        end
      end
    end
  end
end

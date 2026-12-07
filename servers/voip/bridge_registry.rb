# frozen_string_literal: true

require "securerandom"

module Emcp
  module Servers
    module Voip
      # One live bridge socket per VoIP instance. Call state stays here when the
      # socket drops, so list and status still answer.
      class BridgeRegistry
        STALE_AFTER = 45
        EVENT_ID = /\A[A-Za-z0-9_-]{1,80}\z/
        CALL_FIELDS = %w[call_id direction from to state started_at ended_at end_reason channel_id duration_s summary pending_requests outcome details turns].freeze
        ACTIVE_STATES = %w[dialing ringing up].freeze

        Snapshot = Data.define(:connected, :calls, :last_heartbeat_at)

        class << self
          def instance
            @instance ||= new
          end

          def reset!
            @instance = new
          end

          delegate :attach, :detach, :snapshot, :list, :status, :command!, :hello, :heartbeat, :active_count, :upsert_call, :accept_event, :acknowledge, to: :instance
        end

        def initialize
          @mutex = Mutex.new
          @connections = {}
          @calls = {}
          @heartbeats = {}
          @waiters = {}
        end

        def attach(server_id, connection)
          previous = @mutex.synchronize do
            current = @connections[server_id]
            @connections[server_id] = connection
            @heartbeats[server_id] = Time.now
            current unless current.equal?(connection)
          end
          previous&.close
        end

        def detach(server_id, connection)
          waiters = []
          @mutex.synchronize do
            @connections.delete(server_id) if @connections[server_id].equal?(connection)
            @waiters.delete_if do |_id, (owner, waiter)|
              next false unless owner.equal?(connection)

              waiters << waiter
              true
            end
          end
          waiters.each { |waiter| waiter.signal({ "ok" => false, "error" => "bridge_disconnected" }) }
        end

        def snapshot(server_id)
          @mutex.synchronize do
            Snapshot.new(
              connected: live?(server_id),
              calls: call_list(server_id),
              last_heartbeat_at: @heartbeats[server_id]
            )
          end
        end

        def list(server_id, active_only:, limit:)
          snap = snapshot(server_id)
          calls = snap.calls
          calls = calls.select { |call| ACTIVE_STATES.include?(call["state"]) } if active_only
          { "bridge_connected" => snap.connected, "calls" => calls.first(limit) }
        end

        def status(server_id, call_id)
          snap = snapshot(server_id)
          call = snap.calls.find { |item| item["call_id"] == call_id }
          raise Client::Error, "Chiamata sconosciuta" unless call

          call.merge("bridge_connected" => snap.connected)
        end

        def command!(server_id, op, args = {}, timeout: 3)
          waiter = Waiter.new
          command_id = SecureRandom.uuid
          connection = @mutex.synchronize do
            current = live_connection(server_id)
            raise Client::Error, "bridge_disconnected" unless current

            @waiters[command_id] = [ current, waiter ]
            current
          end
          connection.write({ "type" => "command", "commandId" => command_id, "op" => op, "args" => args })
          unless waiter.wait(timeout)
            raise Client::Error, "bridge_timeout"
          end

          payload = waiter.value
          raise Client::Error, payload["error"].to_s unless payload["ok"]

          payload["result"]
        ensure
          @mutex.synchronize { @waiters.delete(command_id) } if command_id
        end

        def hello(server_id, calls)
          @mutex.synchronize do
            @calls[server_id] = normalize_calls(calls)
            @heartbeats[server_id] = Time.now
          end
        end

        def heartbeat(server_id)
          @mutex.synchronize { @heartbeats[server_id] = Time.now }
        end

        def active_count(server_id)
          snapshot(server_id).calls.count { |call| ACTIVE_STATES.include?(call["state"]) }
        end

        def upsert_call(server_id, call)
          @mutex.synchronize do
            calls = (@calls[server_id] ||= {})
            current = calls[call["call_id"]] || { "pending_requests" => [] }
            calls[call["call_id"]] = current.merge(call.slice(*CALL_FIELDS))
          end
        end

        def accept_event(server_id, message)
          event_id = message["eventId"].to_s
          return { "ok" => false, "error" => "event_id" } unless event_id.match?(EVENT_ID)
          return { "ok" => false, "error" => "replay" } unless RequestStore.remember_event!(server_id, event_id)

          @mutex.synchronize { apply_event(server_id, message) }
          { "ok" => true }
        end

        def acknowledge(message)
          waiter = @mutex.synchronize { @waiters[message["commandId"].to_s]&.last }
          waiter&.signal(message)
        end

        private

        def live?(server_id)
          live_connection(server_id) != nil
        end

        def live_connection(server_id)
          connection = @connections[server_id]
          return unless connection

          beat = @heartbeats[server_id]
          return unless beat && (Time.now - beat) <= STALE_AFTER

          connection
        end

        def call_list(server_id)
          (@calls[server_id] || {}).values.map(&:dup)
        end

        def normalize_calls(calls)
          mapped = {}
          Array(calls).each do |item|
            next unless item.is_a?(Hash)

            call_id = item["call_id"].to_s
            next if call_id.empty?

            mapped[call_id] = item.slice(*CALL_FIELDS)
            mapped[call_id]["call_id"] = call_id
            mapped[call_id]["pending_requests"] ||= []
          end
          mapped
        end

        def apply_event(server_id, message)
          call_id = message["callId"].to_s
          return if call_id.empty?

          calls = (@calls[server_id] ||= {})
          current = calls[call_id] || { "call_id" => call_id, "pending_requests" => [] }
          name = message["name"].to_s
          state = { "call.started" => "dialing", "call.inbound" => "up", "call.ended" => "ended", "call.failed" => "failed" }[name]
          if state && !(current["state"] == "up" && state == "dialing")
            current["state"] = state
          end
          current["direction"] = message["direction"] if message["direction"]
          current["from"] = message["from"] if message["from"]
          current["to"] = message["to"] if message["to"]
          current["ended_at"] = message["endedAt"] if message["endedAt"]
          current["end_reason"] = message["endReason"] || message["reason"] if message["endReason"] || message["reason"]
          current["summary"] = message["summary"] if message["summary"]
          current["duration_s"] = message["durationS"] if message["durationS"]
          current["outcome"] = message["outcome"] if message["outcome"]
          current["details"] = message["details"] if message.key?("details")
          current["turns"] = message["turns"] if message["turns"]
          if name == "call.request"
            current["pending_requests"] = Array(current["pending_requests"]) + [ {
              "request_id" => message["requestId"].to_s,
              "request" => message["request"].to_s,
              "deliver_via" => message["deliverVia"].presence || "whatsapp"
            } ]
          elsif message["pending_requests"].is_a?(Array)
            current["pending_requests"] = message["pending_requests"]
          end
          calls[call_id] = current
        end
      end

      class Waiter
        def initialize
          @mutex = Mutex.new
          @cond = ConditionVariable.new
          @done = false
          @value = nil
        end

        def signal(value)
          @mutex.synchronize do
            return if @done

            @value = value
            @done = true
            @cond.broadcast
          end
        end

        def wait(seconds)
          deadline = monotonic + seconds
          @mutex.synchronize do
            until @done
              remaining = deadline - monotonic
              return false if remaining <= 0

              @cond.wait(@mutex, remaining)
            end
          end
          true
        end

        def value
          @value
        end

        private

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end

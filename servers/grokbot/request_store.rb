# frozen_string_literal: true

module Emcp
  module Servers
    module Grokbot
      # Requests sent to Grok Bot and their results. A request id is accepted
      # once: the callback lands only while the entry is still pending.
      module RequestStore
        TTL = 15.minutes

        module_function

        def create(server_id, request_id, tool:)
          Rails.cache.write(
            key(server_id, request_id),
            { "status" => "pending", "tool" => tool, "created_at" => Time.now.utc.iso8601 },
            expires_in: TTL,
          )
        end

        def complete(server_id, request_id, payload)
          current = Rails.cache.read(key(server_id, request_id))
          return false unless current.is_a?(Hash) && current["status"] == "pending"
          return false if payload["tool"].present? && payload["tool"] != current["tool"]

          Rails.cache.write(
            key(server_id, request_id),
            current.merge(
              "status" => "done",
              "ok" => payload["ok"] == true,
              "result" => payload["result"],
              "error" => payload["error"],
              "completed_at" => Time.now.utc.iso8601,
            ),
            expires_in: TTL,
          )
          true
        end

        def fetch(server_id, request_id)
          Rails.cache.read(key(server_id, request_id))
        end

        def wait(server_id, request_id, seconds)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
          loop do
            entry = fetch(server_id, request_id)
            return entry if entry.nil? || entry["status"] == "done"
            return entry if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

            sleep 0.25
          end
        end

        def throttle!(server_id, bucket, limit)
          slot = Time.now.to_i / 600
          cache_key = "grokbot/rate/#{server_id}/#{bucket}/#{slot}"
          count = Rails.cache.read(cache_key).to_i
          raise "Limite raggiunto (#{limit} richieste ogni 10 minuti per #{bucket})" if count >= limit

          Rails.cache.write(cache_key, count + 1, expires_in: 15.minutes)
        end

        def key(server_id, request_id) = "grokbot/req/#{server_id}/#{request_id}"
      end
    end
  end
end

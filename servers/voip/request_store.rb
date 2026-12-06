# frozen_string_literal: true

module Emcp
  module Servers
    module Voip
      # Pending call.request ids and seen event ids. A request id is accepted
      # once, while it is still pending. There is no wait/poll: the live call
      # never blocks on this store.
      module RequestStore
        TTL = 15.minutes

        module_function

        def create(server_id, request_id, call_id:)
          Rails.cache.write(
            request_key(server_id, request_id),
            { "status" => "pending", "call_id" => call_id.to_s, "created_at" => Time.now.utc.iso8601 },
            expires_in: TTL,
          )
        end

        def complete(server_id, request_id, payload)
          current = fetch(server_id, request_id)
          return false unless current.is_a?(Hash) && current["status"] == "pending"

          Rails.cache.write(
            request_key(server_id, request_id),
            current.merge(
              "status" => "done",
              "ok" => payload["ok"] == true,
              "text" => payload["text"].to_s,
              "speak_now" => payload["speakNow"] == true,
              "delivered" => payload["delivered"].to_s,
              "call_id" => payload["callId"].presence || current["call_id"],
              "completed_at" => Time.now.utc.iso8601,
            ),
            expires_in: TTL,
          )
          true
        end

        def fetch(server_id, request_id)
          Rails.cache.read(request_key(server_id, request_id))
        end

        # Returns false when this event id was already accepted.
        def remember_event!(server_id, event_id)
          Rails.cache.write(event_key(server_id, event_id), true, expires_in: TTL, unless_exist: true)
        end

        def request_key(server_id, request_id) = "voip/req/#{server_id}/#{request_id}"
        def event_key(server_id, event_id) = "voip/event/#{server_id}/#{event_id}"
      end
    end
  end
end

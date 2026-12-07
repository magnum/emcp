# frozen_string_literal: true

module Emcp
  module Servers
    module Voip
      # Forwards call events to the Grok Bot routine. The socket thread only
      # enqueues the webhook; it does not wait for the HTTP response.
      class EventRelay
        FORWARDED = %w[call.request call.ended call.failed].freeze

        def self.deliver(server, message)
          name = message["name"].to_s
          return unless FORWARDED.include?(name)
          return if server.webhook_url.blank?

          body = {
            "eventId" => message["eventId"],
            "type" => name,
            "callId" => message["callId"],
            "direction" => message["direction"],
            "from" => message["from"],
            "to" => message["to"],
            "durationS" => message["durationS"],
            "endReason" => message["endReason"],
            "summary" => message["summary"],
            "turns" => message["turns"],
            "outcome" => message["outcome"],
            "details" => message["details"],
            "requestId" => message["requestId"],
            "request" => message["request"],
            "deliverVia" => message["deliverVia"],
            "callStillLive" => message["callStillLive"],
            "openRequests" => message["openRequests"],
            "replyUrl" => server.callback_url,
            "sentAt" => Time.now.iso8601,
            "ttlSeconds" => 900
          }.compact
          server.webhook!(
            :post,
            server.webhook_url,
            body: JSON.generate(body),
            headers: {
              "Authorization" => server.webhook_authorization,
              "Content-Type" => "application/json"
            },
            async: true,
            tags: [ "voip", name ]
          )
        end
      end
    end
  end
end

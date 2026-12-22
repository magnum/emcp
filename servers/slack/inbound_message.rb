# frozen_string_literal: true

module Emcp
  module Servers
    module Slack
      class InboundMessage
        CHANNEL_TYPES = %w[channel group im mpim].freeze

        def initialize(attrs)
          @attributes = attrs.to_h.stringify_keys
        end

        attr_reader :attributes

        def self.from_event(payload)
          event = payload["event"].is_a?(Hash) ? payload["event"].stringify_keys : {}
          channel_id = event["channel"].to_s
          new(
            "message_id" => payload["event_id"].presence || "#{channel_id}:#{event["ts"]}",
            "team_id" => payload["team_id"].to_s,
            "channel_id" => channel_id,
            "channel_type" => channel_type_for(channel_id, event["channel_type"]),
            "sender_id" => event["user"].to_s,
            "text" => event["text"].to_s,
            "ts" => event["ts"].to_s,
            "thread_ts" => event["thread_ts"].to_s,
            "event_ts" => event["event_ts"].to_s,
          )
        end

        def self.channel_type_for(channel_id, explicit = nil)
          type = explicit.to_s
          if CHANNEL_TYPES.include?(type)
            type
          else
            case channel_id.to_s[0]
            when "G" then "group"
            when "D" then "im"
            else "channel"
            end
          end
        end

        def id = attributes["message_id"].to_s

        def chat_id = attributes["channel_id"].to_s

        def text = attributes["text"].to_s

        def chat_type
          type = attributes["channel_type"].to_s
          CHANNEL_TYPES.include?(type) ? type : "channel"
        end

        def mentions_owner? = true

        def timestamp
          seconds = attributes["ts"].to_s.split(".").first
          Time.at(Integer(seconds)).utc.iso8601
        rescue ArgumentError, TypeError
          Time.now.utc.iso8601
        end

        def to_h
          {
            "message_id" => id,
            "timestamp" => timestamp,
            "chat_id" => chat_id,
            "chat_title" => attributes["chat_title"].to_s,
            "chat_type" => chat_type,
            "sender_id" => attributes["sender_id"].to_s,
            "sender_name" => attributes["sender_name"].to_s,
            "text" => text,
            "mentions_owner" => true,
            "team_id" => attributes["team_id"].to_s,
            "ts" => attributes["ts"].to_s,
            "thread_ts" => attributes["thread_ts"].presence,
          }
        end

        def assign(values)
          values.each { |key, value| attributes[key.to_s] = value }
          self
        end
      end
    end
  end
end

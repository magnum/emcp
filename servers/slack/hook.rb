# frozen_string_literal: true

require "uri"
require_relative "dispatch"

module Emcp
  module Servers
    module Slack
      class Hook < ApplicationRecord
        self.table_name = "slack_hooks"

        include Webhookable

        belongs_to :mcp_server
        has_many :receipts, class_name: "Emcp::Servers::Slack::Hook::Receipt",
                 foreign_key: :slack_hook_id, dependent: :destroy, inverse_of: :hook

        encrypts :secret
        self.filter_attributes += [ :secret ]

        CHANNEL_TYPES = {
          "channel" => "Public channels",
          "group" => "Private channels",
          "mpim" => "Group direct messages",
          "im" => "Direct messages",
        }.freeze

        WHEN_OPTIONS = {
          "always" => "Always (autoresponder)",
          "mention" => "Mention",
          "word" => "Word",
        }.freeze

        normalizes :url, with: ->(value) { value.to_s.strip }
        normalizes :secret_header, with: ->(value) { value.to_s.strip }
        normalizes :channel_ids, with: ->(value) { value.to_s.split(/[\s,]+/).map(&:strip).reject(&:blank?).uniq.join(",") }
        normalizes :consider_words, with: ->(value) { value.to_s.split(",").map(&:strip).reject(&:blank?).join(", ") }

        validates :url, :secret, :secret_header, presence: true
        validates :secret, length: { minimum: 8 }, format: { without: /[\r\n]/ }
        validates :secret_header, format: { with: /\A[A-Za-z0-9-]+\z/ }
        validate :https_url

        scope :enabled, -> { where(enabled: true) }

        def self.model_name
          ActiveModel::Name.new(self, nil, "SlackHook")
        end

        def self.normalize_respond_when(value)
          picked = Array(value).flat_map { |part| part.to_s.split(",") }.map(&:strip).reject(&:blank?)
          options = WHEN_OPTIONS.keys.select { |option| picked.include?(option) }
          options = [ "always" ] if options.include?("always")
          options.join(",")
        end

        def self.normalize_channel_types(value)
          picked = Array(value).flat_map { |part| part.to_s.split(",") }.map(&:strip).reject(&:blank?)
          CHANNEL_TYPES.keys.select { |kind| picked.include?(kind) }.join(",")
        end

        def channel_types=(value)
          super(self.class.normalize_channel_types(value))
        end

        def selected_channel_types
          channel_types.to_s.split(",").map(&:strip).reject(&:blank?)
        end

        def accepts_channel_type?(type)
          selected_channel_types.include?(type.to_s)
        end

        def respond_when=(value)
          super(self.class.normalize_respond_when(value))
        end

        def selected_respond_whens
          respond_when.to_s.split(",").map(&:strip).reject(&:blank?)
        end

        def respond_when_checked?(option)
          selected = selected_respond_whens
          if option == "always"
            selected.include?("always")
          else
            selected.include?(option) && !selected.include?("always")
          end
        end

        def accepts_channel_id?(channel_id)
          allowed = channel_ids.to_s.split(",").map(&:strip).reject(&:blank?)
          allowed.empty? || allowed.include?(channel_id.to_s)
        end

        def deliver_message!(message)
          Dispatch.new(self, message).deliver!
        end

        def post_mention!(message, decision)
          row = message.to_h
          row["matched_words"] = decision.matched_words
          row["match_reason"] = decision.match_reason
          webhook = webhook!(
            :post,
            url,
            body: JSON.generate(payload(message, row)),
            headers: request_headers,
            async: true,
            tags: [ "slack", "messages.received", decision.match_reason ],
          )
          receipts.where(message_id: message.id, webhook_id: nil).update_all(webhook_id: webhook.id)
          webhook
        end

        def deliver_test!
          webhook!(
            :post,
            url,
            body: {
              event: "webhook.test",
              instance: mcp_server.activity_log_code,
              webhook_id: id,
              timestamp: Time.now.utc.iso8601,
            }.to_json,
            headers: request_headers,
            async: false,
            tags: [ "slack", "test" ],
          ).reload
        end

        def request_headers
          {
            "Content-Type" => "application/json",
            secret_header => "Bearer #{secret}",
          }
        end

        def as_json(options = nil)
          options ||= {}
          super(options.merge(except: Array(options[:except]) + [ :secret ]))
        end

        class Receipt < ApplicationRecord
          self.table_name = "slack_hook_receipts"

          belongs_to :hook, class_name: "Emcp::Servers::Slack::Hook", foreign_key: :slack_hook_id, inverse_of: :receipts
          belongs_to :webhook, optional: true

          enum :outcome, { sent: "sent", filtered: "filtered" }, validate: true
        end

        private

        def payload(message, row)
          {
            "event" => "messages.received",
            "instance" => mcp_server.activity_log_code,
            "webhook_id" => id,
            "chat_id" => message.chat_id,
            "chat_title" => row["chat_title"],
            "chat_type" => message.chat_type,
            "team_id" => row["team_id"],
            "messages" => [ row ],
          }
        end

        def https_url
          uri = URI.parse(url.to_s)
          schemes = Rails.env.production? ? %w[https] : %w[http https]
          if schemes.include?(uri.scheme) && uri.host.present?
            nil
          else
            errors.add(:url, "must be an https URL")
          end
        rescue URI::InvalidURIError
          errors.add(:url, "must be an https URL")
        end
      end
    end
  end
end

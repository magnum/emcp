# frozen_string_literal: true

require_relative "aggregator"

module Emcp
  module Servers
    module Telegram
      class Dispatch
        Decision = Struct.new(:deliver, :skip_reason, :match_reason, :matched_words, keyword_init: true) do
          def deliver? = deliver
        end

        def initialize(hook, message)
          @hook = hook
          @message = message
        end

        def deliver!
          return if message.id.blank?
          return if hook.receipts.exists?(message_id: message.id)

          decision = decision_for
          receipt = hook.receipts.create!(
            message_id: message.id,
            outcome: decision.deliver? ? "sent" : "filtered",
            reason: decision.deliver? ? decision.match_reason : decision.skip_reason,
          )
          Aggregator.enqueue(hook, message, decision) if decision.deliver?
          receipt
        rescue ActiveRecord::RecordNotUnique
          nil
        end

        def decision_for
          return skip("skip_webhook") if message.skip_webhook?
          return skip("channel") if hook.ignore_channels? && message.channel?
          return skip(message.chat_type) unless hook.accepts_chat_type?(message.chat_type)
          return skip("chat_id") unless hook.accepts_chat_id?(message.chat_id)
          return skip("muted") if hook.ignore_muted? && message.muted?

          words = matched_words(message.text)
          if message.from_me?
            return skip("owner_status") if owner_status_blocks?
            if words.any?
              return deliver_decision("word", words)
            end

            return skip("from_me")
          end

          return skip("mention") if hook.mentions_only? && !message.private? && !message.mentions_owner?
          return skip("owner_status") if owner_status_blocks?

          triggers = hook.selected_respond_whens
          return skip("never") if triggers.empty?
          return deliver_decision("always", words) if triggers.include?("always")
          return deliver_decision("mention", words) if triggers.include?("mention") && message.mentions_owner?
          return deliver_decision("word", words) if triggers.include?("word") && words.any?

          skip(triggers.include?("mention") ? "mention" : "words")
        end

        private

        attr_reader :hook, :message

        def owner_status_blocks?
          case hook.respond_by_status
          when "active"
            !hook.owner_active?
          when "away"
            !hook.owner_away?
          else
            false
          end
        end

        def matched_words(text)
          tokens = hook.consider_words.to_s.split(",").map(&:strip).reject(&:blank?)
          return [] if text.blank?

          tokens.select { |token| text.match?(/(?<![[:alnum:]_])#{Regexp.escape(token)}(?![[:alnum:]_])/i) }
        end

        def deliver_decision(reason, words)
          Decision.new(deliver: true, match_reason: reason, matched_words: words)
        end

        def skip(reason)
          Decision.new(deliver: false, skip_reason: reason, matched_words: [])
        end
      end
    end
  end
end

# frozen_string_literal: true

module Emcp
  module Servers
    module Slack
      class Dispatch
        Decision = Struct.new(:deliver, :skip_reason, :match_reason, :matched_words, keyword_init: true) do
          def deliver? = deliver
        end

        def initialize(hook, message)
          @hook = hook
          @message = message
        end

        def deliver!
          if message.id.blank? || hook.receipts.exists?(message_id: message.id)
            nil
          else
            decision = decision_for
            receipt = hook.receipts.create!(
              message_id: message.id,
              outcome: decision.deliver? ? "sent" : "filtered",
              reason: decision.deliver? ? decision.match_reason : decision.skip_reason,
            )
            if decision.deliver?
              webhook = hook.post_mention!(message, decision)
              receipt.update!(webhook: webhook)
            end
            receipt
          end
        rescue ActiveRecord::RecordNotUnique
          nil
        end

        def decision_for
          words = matched_words(message.text)
          triggers = hook.selected_respond_whens
          if !hook.accepts_channel_type?(message.chat_type)
            skip(message.chat_type)
          elsif !hook.accepts_channel_id?(message.chat_id)
            skip("channel_id")
          elsif triggers.empty?
            skip("never")
          elsif triggers.include?("always")
            deliver_decision("always", words)
          elsif triggers.include?("mention") && message.mentions_owner?
            deliver_decision("mention", words)
          elsif triggers.include?("word") && words.any?
            deliver_decision("word", words)
          else
            skip(triggers.include?("mention") ? "mention" : "words")
          end
        end

        private

        attr_reader :hook, :message

        def matched_words(text)
          tokens = hook.consider_words.to_s.split(",").map(&:strip).reject(&:blank?)
          if text.blank?
            []
          else
            tokens.select { |token| text.match?(/(?<![[:alnum:]_])#{Regexp.escape(token)}(?![[:alnum:]_])/i) }
          end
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

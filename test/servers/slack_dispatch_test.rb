# frozen_string_literal: true

require "test_helper"
require Rails.root.join("servers/slack/hook").to_s
require Rails.root.join("servers/slack/inbound_message").to_s

class SlackDispatchTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @server = mcp_server_for("slack")
    @hook = @server.slack_hooks.create!(
      url: "https://example.com/hook",
      secret: "supersecret",
      enabled: true,
    )
  end

  test "defaults stay off and mention is the selected trigger" do
    fresh = @server.slack_hooks.create!(url: "https://example.com/other", secret: "supersecret")
    refute fresh.enabled?
    assert_equal "channel,group", fresh.channel_types
    assert_equal "mention", fresh.respond_when
    assert_equal "bot", fresh.consider_words
  end

  test "word mode skips a mention that does not contain the word" do
    @hook.update!(respond_when: "word", consider_words: "bot")
    message = mention(text: "<@UBOT> ciao")

    assert_no_enqueued_jobs only: WebhookJob do
      @hook.deliver_message!(message)
    end
    receipt = @hook.receipts.find_by!(message_id: message.id)
    assert receipt.filtered?
    assert_equal "words", receipt.reason
  end

  test "word mode sends a mention that contains the word" do
    @hook.update!(respond_when: "word", consider_words: "bot")
    message = mention(text: "<@UBOT> bot per favore")

    assert_enqueued_jobs 1, only: WebhookJob do
      @hook.deliver_message!(message)
    end
    assert_equal "word", @hook.receipts.find_by!(message_id: message.id).reason
  end

  private

  def mention(text:)
    Emcp::Servers::Slack::InboundMessage.new(
      "message_id" => "Ev-word",
      "channel_id" => "C1",
      "channel_type" => "channel",
      "sender_id" => "U1",
      "text" => text,
      "ts" => "1797946800.000100",
      "team_id" => "T1",
    )
  end
end

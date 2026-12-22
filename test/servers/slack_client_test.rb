# frozen_string_literal: true

require "test_helper"

class SlackClientTest < ActiveSupport::TestCase
  test "classifies read methods and rejects unsafe names" do
    assert Emcp::Servers::Slack::Client.read_method?("conversations.history")
    assert Emcp::Servers::Slack::Client.read_method?("search.messages")
    assert Emcp::Servers::Slack::Client.read_method?("users.lookupByEmail")
    refute Emcp::Servers::Slack::Client.read_method?("chat.postMessage")
    refute Emcp::Servers::Slack::Client.read_method?("oauth.v2.access")

    client = Emcp::Servers::Slack::Client.new(token: "xoxp-test")
    error = assert_raises(Emcp::Servers::Slack::Client::Error) { client.call("https://evil.example") }
    assert_match(/not valid/, error.message)

    error = assert_raises(Emcp::Servers::Slack::Client::Error) { client.call("oauth.v2.access") }
    assert_match(/cannot be called/, error.message)
  end

  test "normalizes a user token nested under authed_user" do
    payload = Emcp::Servers::Slack::Client.normalize_token_payload(
      "ok" => true,
      "team" => { "id" => "T1", "name" => "Acme" },
      "authed_user" => {
        "id" => "U1",
        "access_token" => "xoxp-user",
        "refresh_token" => "xoxe-refresh",
        "token_type" => "user",
      },
    )

    assert_equal "xoxp-user", payload["access_token"]
    assert_equal "xoxe-refresh", payload["refresh_token"]
    assert_equal "user", payload["token_type"]
  end

  test "authorization url requests user scopes for one workspace hint" do
    previous = ENV["SLACK_CLIENT_ID"]
    ENV["SLACK_CLIENT_ID"] = "123.456"
    url = Emcp::Servers::Slack::Client.authorization_url(
      callback_url: "https://emcp.example/servers/slack/9/oauth_callback",
      state: "state-1",
      scopes: "channels:history,chat:write",
      team_id: "T01234567",
    )

    assert_includes url, "https://slack.com/oauth/v2/authorize?"
    assert_includes url, "user_scope=channels%3Ahistory%2Cchat%3Awrite"
    assert_includes url, "team=T01234567"
    assert_includes url, "redirect_uri=https%3A%2F%2Femcp.example%2Fservers%2Fslack%2F9%2Foauth_callback"
  ensure
    previous.nil? ? ENV.delete("SLACK_CLIENT_ID") : ENV["SLACK_CLIENT_ID"] = previous
  end
end

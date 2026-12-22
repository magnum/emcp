# frozen_string_literal: true

require "openssl"
require "test_helper"

class SlackEventsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @user = users(:one)
    @server = mcp_server_for("slack", user: @user)
    @server.persist_credentials!(
      "SLACK_SIGNING_SECRET" => "signing-secret",
      "SLACK_TEAM_ID" => "T1",
    )
  end

  test "rejects a bad signature and answers the url challenge" do
    post slack_events_mcp_server_path(@server), params: challenge_body, headers: { "CONTENT_TYPE" => "application/json" }
    assert_response :unauthorized

    post_signed(challenge_body)
    assert_response :success
    assert_equal "challenge-token", response.parsed_body["challenge"]
  end

  test "forwards an enabled mention once and shows the webhook form" do
    hook = @server.slack_hooks.create!(
      url: "https://example.com/hook",
      secret: "supersecret",
      secret_header: "Authorization",
      enabled: true,
    )

    assert_enqueued_jobs 1, only: SlackMentionJob do
      post_signed(mention_body)
    end
    assert_response :success

    assert_enqueued_jobs 1, only: WebhookJob do
      perform_enqueued_jobs only: SlackMentionJob
    end
    assert hook.receipts.find_by!(message_id: "Ev1").sent?

    post_signed(mention_body)
    assert_response :success
    assert_no_enqueued_jobs only: WebhookJob do
      perform_enqueued_jobs only: SlackMentionJob
    end
    assert_equal 1, hook.receipts.where(message_id: "Ev1").count

    post sign_in_path, params: { email: @user.email, password: "password123" }
    get mcp_server_path(@server)
    assert_response :success
    assert_includes response.body, @server.slack_events_url
    refute_includes response.body, "supersecret"
    assert_select "a[href='#{new_mcp_server_webhook_path(@server)}']", text: "Add webhook"

    get new_mcp_server_webhook_path(@server)
    assert_response :success
    assert_select "input[name='slack_hook[enabled]']"
    assert_select "input[name='slack_hook[channel_types][]'][value='channel'][checked]"
    assert_select "input[name='slack_hook[respond_when][]'][value='mention'][checked]"
    assert_select "input[name='whatsapp_hook[url]']", count: 0

    get auth_mcp_server_path(@server)
    assert_response :success
    assert_select "input[name='slack_signing_secret']"
    assert_select "h2", text: "Connect a Slack workspace"
    assert_includes response.body, "Pick features"
    assert_includes response.body, "channels:history"
    assert_includes response.body, "chat:write"
    assert_includes response.body, "app_mentions:read"
    assert_includes response.body, "app_mention"

    get mcp_server_path(@server)
    assert_response :success
    assert_select "h2", text: "Connect a Slack workspace"
    assert_includes response.body, "User Token Scopes, read"
    assert_includes response.body, "search:read"
    assert_includes response.body, "Bot Token Scopes"
  end

  test "a disabled webhook and another workspace do not send" do
    @server.slack_hooks.create!(
      url: "https://example.com/hook",
      secret: "supersecret",
      enabled: false,
    )

    post_signed(mention_body)
    assert_response :success
    assert_no_enqueued_jobs only: WebhookJob do
      perform_enqueued_jobs only: SlackMentionJob
    end

    assert_no_enqueued_jobs only: SlackMentionJob do
      post_signed(mention_body(team_id: "T2", event_id: "Ev2"))
    end
    assert_response :success
  end

  private

  def challenge_body
    { type: "url_verification", challenge: "challenge-token" }.to_json
  end

  def mention_body(team_id: "T1", event_id: "Ev1")
    {
      type: "event_callback",
      team_id: team_id,
      event_id: event_id,
      event: {
        type: "app_mention",
        user: "U1",
        text: "<@UBOT> ciao",
        ts: "1797946800.000100",
        channel: "C1",
        event_ts: "1797946800.000100",
      },
    }.to_json
  end

  def post_signed(body)
    timestamp = Time.now.to_i.to_s
    signature = "v0=#{OpenSSL::HMAC.hexdigest("SHA256", "signing-secret", "v0:#{timestamp}:#{body}")}"
    post slack_events_mcp_server_path(@server),
         params: body,
         headers: {
           "CONTENT_TYPE" => "application/json",
           "X-Slack-Request-Timestamp" => timestamp,
           "X-Slack-Signature" => signature,
         }
  end
end

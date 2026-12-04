# frozen_string_literal: true

require "test_helper"

class McpServers::AuthControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @server = mcp_server_for("whatsapp")
    post sign_in_path, params: { email: @user.email, password: "password123" }
  end

  test "whatsapp auth page shows the saved bridge url and not the token" do
    previous_url = ENV["WHATSAPP_BRIDGE_URL"]
    previous_token = ENV["WHATSAPP_BRIDGE_TOKEN"]
    ENV.delete("WHATSAPP_BRIDGE_URL")
    ENV.delete("WHATSAPP_BRIDGE_TOKEN")
    @server.update!(credentials: {
      "WHATSAPP_BRIDGE_URL" => "http://bridge.internal:8080",
      "WHATSAPP_BRIDGE_TOKEN" => "bridge-token-value",
    }.to_json)

    get auth_mcp_server_path(@server)

    assert_response :success
    assert_select "input[name='whatsapp_bridge_url'][value='http://bridge.internal:8080']"
    assert_select "input[name='whatsapp_bridge_token'][value='bridge-token-value']", count: 0
    assert_match(/server page/, response.body)
  ensure
    previous_url ? ENV["WHATSAPP_BRIDGE_URL"] = previous_url : ENV.delete("WHATSAPP_BRIDGE_URL")
    previous_token ? ENV["WHATSAPP_BRIDGE_TOKEN"] = previous_token : ENV.delete("WHATSAPP_BRIDGE_TOKEN")
  end

  test "grokbot auth page shows the routine prompt for this instance and hides the token" do
    server = mcp_server_for("grokbot")
    token = "c" * 32
    server.persist_credentials!(
      "GROKBOT_WEBHOOK_URL" => "https://hooks.example.test/grokbot",
      "GROKBOT_WEBHOOK_AUTH" => "Bearer webhook-secret",
      "GROKBOT_CALLBACK_TOKEN" => token,
    )

    get auth_mcp_server_path(server)

    assert_response :success
    assert_match(/Richieste emcp grokbot/, response.body)
    assert_includes response.body, server.callback_url
    assert_select "code", text: server.allow_rule
    refute_includes response.body, "/servers/:id/"
    refute_includes response.body, token
    refute_includes response.body, "webhook-secret"
    assert_select "pre.max-h-48", text: /Richieste emcp grokbot/
    assert_select "[data-controller='clipboard'] input[name='grokbot_webhook_url']"
    assert_select "[data-controller='clipboard'] input[name='grokbot_webhook_auth']", count: 0
    assert_select "[data-controller='clipboard'] input[name='grokbot_callback_token']", count: 0
    assert_select "button[aria-label='Copy']"
  ensure
    %w[GROKBOT_WEBHOOK_URL GROKBOT_WEBHOOK_AUTH GROKBOT_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
  end

  test "whatsapp auth page shows pairing panel and start pairing" do
    get auth_mcp_server_path(@server)

    assert_response :success
    assert_match(/Link a WhatsApp account/, response.body)
    assert_match(/Pairing QR/, response.body)
    assert_select "input[type=submit][value='Start pairing']"
    assert_select "[data-controller='whatsapp-pairing']"
  end
end

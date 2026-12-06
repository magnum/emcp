# frozen_string_literal: true

require "test_helper"

class McpServers::Voip::EventsControllerTest < ActionDispatch::IntegrationTest
  TOKEN = "b" * 32
  BODY = '{"eventId":"evt-1","type":"call.started"}'
  GOLDEN = "sha256=043b358c0ce68c3e0b4be5444219098f23646fb8c5df7f10f5ceaf9776bc68ce"

  setup do
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server = mcp_server_for("voip")
    @server.persist_credentials!(
      "VOIP_BRIDGE_URL" => "https://bridge.example.test",
      "VOIP_BRIDGE_TOKEN" => TOKEN,
      "VOIP_CALLBACK_TOKEN" => "c" * 32,
    )
  end

  teardown do
    %w[VOIP_BRIDGE_URL VOIP_BRIDGE_TOKEN VOIP_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
    Rails.cache = @previous_cache
  end

  test "the signature fixture matches timestamp dot body" do
    assert_equal GOLDEN, Emcp::Servers::Voip::Signature.header(TOKEN, "1700000000", BODY)
  end

  test "rejects a missing token" do
    post_event(@server, BODY, token: nil, timestamp: Time.now.to_i)

    assert_response :unauthorized
  end

  test "rejects another server type" do
    other = mcp_server_for("browser")

    post_event(other, BODY, token: TOKEN, timestamp: Time.now.to_i)

    assert_response :not_found
  end

  test "rejects a bad signature and a stale timestamp" do
    post_event(@server, BODY, token: TOKEN, timestamp: Time.now.to_i, signature: "sha256=#{"0" * 64}")
    assert_response :unauthorized

    post_event(@server, BODY, token: TOKEN, timestamp: Time.now.to_i - 301)
    assert_response :unauthorized
  end

  test "accepts one event id and rejects the replay" do
    stamp = Time.now.to_i
    post_event(@server, BODY, token: TOKEN, timestamp: stamp)
    assert_response :accepted

    post_event(@server, BODY, token: TOKEN, timestamp: stamp)
    assert_response :unprocessable_entity
  end

  test "rejects a body over 1 megabyte" do
    raw = %({"eventId":"evt-1","padding":"#{"x" * 1.megabyte}"})
    post_event(@server, raw, token: TOKEN, timestamp: Time.now.to_i)

    assert_response :content_too_large
  end

  private

  def post_event(server, body, token:, timestamp:, signature: nil)
    signature ||= Emcp::Servers::Voip::Signature.header(TOKEN, timestamp, body)
    headers = {
      "CONTENT_TYPE" => "application/json",
      "X-Voip-Timestamp" => timestamp.to_s,
      "X-Voip-Signature" => signature
    }
    headers["X-Bridge-Token"] = token if token
    post voip_events_mcp_server_path(server), params: body, headers: headers
  end
end

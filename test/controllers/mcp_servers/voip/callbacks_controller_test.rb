# frozen_string_literal: true

require "test_helper"

class McpServers::Voip::CallbacksControllerTest < ActionDispatch::IntegrationTest
  TOKEN = "c" * 32

  setup do
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server = mcp_server_for("voip")
    @server.persist_credentials!(
      "VOIP_BRIDGE_URL" => "https://bridge.example.test",
      "VOIP_BRIDGE_TOKEN" => "b" * 32,
      "VOIP_CALLBACK_TOKEN" => TOKEN,
    )
  end

  teardown do
    %w[VOIP_BRIDGE_URL VOIP_BRIDGE_TOKEN VOIP_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
    Rails.cache = @previous_cache
  end

  test "rejects a missing token" do
    post voip_callback_mcp_server_path(@server), params: payload(SecureRandom.uuid), as: :json

    assert_response :unauthorized
  end

  test "rejects another server type" do
    other = mcp_server_for("browser")

    post voip_callback_mcp_server_path(other),
         params: payload(SecureRandom.uuid),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json

    assert_response :not_found
  end

  test "rejects an unknown request and accepts one delivery" do
    request_id = SecureRandom.uuid
    post voip_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :unprocessable_entity

    Emcp::Servers::Voip::RequestStore.create(@server.id, request_id, call_id: "c-#{'a' * 32}")
    post voip_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :accepted

    post voip_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :unprocessable_entity

    stored = Emcp::Servers::Voip::RequestStore.fetch(@server.id, request_id)
    assert_equal true, stored["ok"]
    assert_equal "fatto", stored["text"]
    assert_equal true, stored["speak_now"]
  end

  test "rejects a body over 1 megabyte" do
    request_id = SecureRandom.uuid
    Emcp::Servers::Voip::RequestStore.create(@server.id, request_id, call_id: "c-#{'a' * 32}")

    post voip_callback_mcp_server_path(@server),
         params: payload(request_id).merge("padding" => "x" * 1.megabyte),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json

    assert_response :content_too_large
  end

  private

  def payload(request_id)
    {
      "requestId" => request_id,
      "callId" => "c-#{'a' * 32}",
      "ok" => true,
      "text" => "fatto",
      "speakNow" => true
    }
  end
end

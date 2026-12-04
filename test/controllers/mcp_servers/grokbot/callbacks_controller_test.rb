# frozen_string_literal: true

require "test_helper"

class GrokbotCallbacksControllerTest < ActionDispatch::IntegrationTest
  TOKEN = "c" * 32

  setup do
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server = mcp_server_for("grokbot")
    @server.persist_credentials!(
      "GROKBOT_WEBHOOK_URL" => "https://hooks.example.test/grokbot",
      "GROKBOT_WEBHOOK_AUTH" => "Bearer webhook-secret",
      "GROKBOT_CALLBACK_TOKEN" => TOKEN,
    )
  end

  teardown do
    %w[GROKBOT_WEBHOOK_URL GROKBOT_WEBHOOK_AUTH GROKBOT_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
    Rails.cache = @previous_cache
  end

  test "rejects a missing token" do
    post grokbot_callback_mcp_server_path(@server), params: payload(SecureRandom.uuid), as: :json

    assert_response :unauthorized
  end

  test "rejects another server type" do
    other = mcp_server_for("browser")

    post grokbot_callback_mcp_server_path(other),
         params: payload(SecureRandom.uuid),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json

    assert_response :not_found
  end

  test "rejects an unknown request and accepts one delivery" do
    request_id = SecureRandom.uuid
    post grokbot_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :unprocessable_entity

    Emcp::Servers::Grokbot::RequestStore.create(@server.id, request_id, tool: "list_bots")
    post grokbot_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :accepted

    post grokbot_callback_mcp_server_path(@server),
         params: payload(request_id),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json
    assert_response :unprocessable_entity

    stored = Emcp::Servers::Grokbot::RequestStore.fetch(@server.id, request_id)
    assert_equal true, stored["ok"]
    assert_equal [ { "id" => "notes" } ], stored["result"]["bots"]
  end

  test "rejects a body over 1 megabyte" do
    request_id = SecureRandom.uuid
    Emcp::Servers::Grokbot::RequestStore.create(@server.id, request_id, tool: "list_bots")

    post grokbot_callback_mcp_server_path(@server),
         params: payload(request_id).merge("padding" => "x" * 1.megabyte),
         headers: { "Authorization" => "Bearer #{TOKEN}" },
         as: :json

    assert_response :content_too_large
  end

  private

  def payload(request_id)
    {
      "requestId" => request_id,
      "tool" => "list_bots",
      "ok" => true,
      "result" => { "bots" => [ { "id" => "notes" } ] }
    }
  end
end

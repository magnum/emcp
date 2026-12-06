# frozen_string_literal: true

require "test_helper"

class McpServers::Voip::BridgeSocketsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @server = mcp_server_for("voip")
    @server.persist_credentials!("VOIP_BRIDGE_TOKEN" => "b" * 32)
  end

  teardown do
    ENV.delete("VOIP_BRIDGE_TOKEN")
  end

  test "a missing token is rejected" do
    get "/servers/voip/#{@server.id}/bridge_ws"

    assert_response :unauthorized
  end

  test "the path is only for a voip instance" do
    get "/servers/whatsapp/#{@server.id}/bridge_ws", headers: { "Authorization" => "Bearer #{'b' * 32}" }

    assert_response :not_found
  end

  test "a plain get is not upgraded" do
    get "/servers/voip/#{@server.id}/bridge_ws", headers: { "Authorization" => "Bearer #{'b' * 32}" }

    assert_response :upgrade_required
  end
end

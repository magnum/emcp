# frozen_string_literal: true

require "test_helper"

class HostMcpControllerTest < ActionDispatch::IntegrationTest
  setup do
    ENV["API_KEY_HMAC_SECRET_KEY"] ||= "test-api-key-hmac-secret"
    @user = users(:one)
    provision_mcp_servers!(@user)
    @token = @user.api_key!
  end

  test "mcp endpoint rejects missing bearer" do
    post host_mcp_path,
         params: { jsonrpc: "2.0", id: 1, method: "initialize", params: {} }.to_json,
         headers: { "CONTENT_TYPE" => "application/json" }
    assert_response :unauthorized
    assert_match %r{oauth-protected-resource/mcp}, response.headers["WWW-Authenticate"]
  end

  test "tools/list returns account tools" do
    post host_mcp_path,
         params: { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }.to_json,
         headers: mcp_headers
    assert_response :success
    names = JSON.parse(response.body).dig("result", "tools").map { |tool| tool["name"] }
    assert_includes names, "emcp_list_servers"
    assert_includes names, "emcp_list_contexts"
    assert_includes names, "emcp_create_context"
    assert_includes names, "emcp_configure_server"
    assert_includes names, "emcp_service_info"
  end

  test "lists servers and returns live context service_info" do
    context = create_context!(user: @user, name: "House", servers: [ mcp_server_for("hey") ])

    listed = call_host_tool("emcp_list_servers")
    assert listed.any? { |row| row["code"] == "hey" }

    contexts = call_host_tool("emcp_list_contexts")
    assert_equal "House", contexts.first["name"]
    assert_equal context.id, contexts.first["id"]

    info = call_host_tool("emcp_service_info", { "server" => context.activity_log_code })
    assert_equal "context", info.dig("detail", "kind")
    assert_equal context.id, info.dig("server", "id")
    assert info.key?("service_state")
    assert info.key?("authenticated")
  end

  test "creates and updates a context and attaches a server" do
    created = call_host_tool("emcp_create_context", { "name" => "Work", "tags" => "office" })
    assert_equal "Work", created["name"]
    assert_includes created["tags"], "office"

    updated = call_host_tool("emcp_update_context", { "context" => created["id"].to_s, "name" => "Studio", "active" => false })
    assert_equal "Studio", updated["name"]
    assert_equal false, updated["active"]

    hey = mcp_server_for("hey")
    attached = call_host_tool("emcp_add_context_server", { "context" => "Studio", "server" => hey.activity_log_code })
    assert_equal hey.id, attached["id"]
  end

  test "creates a server and configures non-secret fields without echoing secrets" do
    created = call_host_tool("emcp_create_server", { "type" => "generic", "name" => "Remote" })
    assert_equal "generic", created["code"]
    assert_equal "Remote", created["name"]

    configured = call_host_tool(
      "emcp_configure_server",
      {
        "server" => created["id"].to_s,
        "credentials" => {
          "generic_url" => "https://example.test/mcp",
          "generic_auth_type" => "oauth",
        },
      },
    )
    assert_equal "https://example.test/mcp", configured["auth_fields"].find { |field| field["name"] == "generic_url" }["value"]
    token_field = configured["auth_fields"].find { |field| field["name"] == "generic_token" }
    assert_nil token_field["value"]
    refute_includes configured.to_json, "generic_token\":\"secret"
    assert_match %r{/servers/#{created["id"]}/auth}, configured["auth_url"]
  end

  test "oauth discovery describes the account endpoint" do
    get "/.well-known/oauth-protected-resource/mcp"
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "#{Emcp.public_url}/mcp", body["resource"]
    assert_includes body["authorization_servers"], "#{Emcp.public_url}/mcp"
  end

  private

  def mcp_headers
    {
      "CONTENT_TYPE" => "application/json",
      "AUTHORIZATION" => "Bearer #{@token}",
    }
  end

  def call_host_tool(name, arguments = {})
    post host_mcp_path,
         params: {
           jsonrpc: "2.0",
           id: 9,
           method: "tools/call",
           params: { name: name, arguments: arguments },
         }.to_json,
         headers: mcp_headers
    assert_response :success
    payload = JSON.parse(response.body)
    text = payload.dig("result", "content", 0, "text").to_s
    refute text.start_with?("ERROR:"), text
    payload.dig("result", "structuredContent", "data") || JSON.parse(text)
  end
end

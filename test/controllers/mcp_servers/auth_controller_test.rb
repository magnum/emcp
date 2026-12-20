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
      "WHATSAPP_BRIDGE_TOKEN" => "bridge-token-value"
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

  test "whatsapp auth page shows pairing panel and start pairing" do
    get auth_mcp_server_path(@server)

    assert_response :success
    assert_match(/Link a WhatsApp account/, response.body)
    assert_match(/Pairing QR/, response.body)
    assert_select "input[type=submit][value='Start pairing']"
    assert_select "[data-controller='whatsapp-pairing']"
  end

  test "generic auth page can refresh tools" do
    server = mcp_server_for("generic")

    post auth_refresh_tools_mcp_server_path(server)

    assert_redirected_to auth_mcp_server_path(server)
    assert_match(/Tools refreshed \(0\)/, flash[:notice])
  end

  test "generic auth page offers Connect with OAuth after Save credentials" do
    server = mcp_server_for("generic")
    McpServerType.where(code: "generic").update_all(oauth_token_retrieval: true)

    get auth_mcp_server_path(server)

    assert_response :success
    body = response.body
    save_at = body.index("Save credentials")
    oauth_at = body.index("Connect with OAuth")
    refresh_at = body.index("Refresh tools")

    assert save_at, "expected Save credentials"
    assert oauth_at, "expected Connect with OAuth"
    assert refresh_at, "expected Refresh tools"
    assert_operator save_at, :<, oauth_at, "Save credentials should appear before Connect with OAuth"
    assert_operator oauth_at, :<, refresh_at, "Connect with OAuth should appear before Refresh tools"
    assert_select "form#server-auth-oauth[action=?]", provider_oauth_mcp_server_path(server)
    assert_select "form#server-auth-oauth input[type=submit][value='Connect with OAuth']"
    assert_select "input[type=submit][value='Connect with OAuth'][formaction]", count: 0
  end

  test "connect with oauth accepts the csrf token issued for its own form" do
    previous = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true

    server = mcp_server_for("generic")
    McpServerType.where(code: "generic").update_all(oauth_token_retrieval: true)
    get auth_mcp_server_path(server)
    assert_response :success

    token = css_select("form#server-auth-oauth input[name=authenticity_token]").first["value"]
    original_call = Emcp::Servers::Generic::Server.instance_method(:oauth_call)
    original_prepare = Emcp::Servers::Generic::Server.instance_method(:prepare_provider_oauth!)
    Emcp::Servers::Generic::Server.define_method(:prepare_provider_oauth!) { |_params| true }
    Emcp::Servers::Generic::Server.define_method(:oauth_call) do |callback_url:, state:|
      {
        authorization_url: "https://auth.example/authorize?state=#{state}",
        code_verifier: "verifier",
        client_id: "client",
        resource: "https://mcp.example",
        token_endpoint: "https://auth.example/token",
      }
    end

    post provider_oauth_mcp_server_path(server), params: {
      authenticity_token: token,
      generic_url: "https://mcp.forecaster.biz",
      commit: "Connect with OAuth",
    }

    assert_response :redirect
    assert_match %r{\Ahttps://auth\.example/authorize}, response.redirect_url
  ensure
    ActionController::Base.allow_forgery_protection = previous
    Emcp::Servers::Generic::Server.define_method(:oauth_call, original_call) if original_call
    Emcp::Servers::Generic::Server.define_method(:prepare_provider_oauth!, original_prepare) if original_prepare
  end
end

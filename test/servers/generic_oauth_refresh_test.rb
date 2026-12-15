# frozen_string_literal: true

require "test_helper"
require "json"

class GenericOauthRefreshTest < ActiveSupport::TestCase
  TOKEN_URL = "https://auth.example.test/token"

  setup do
    @server = mcp_server_for("generic")
    @server.update!(allow_write: true, service_token_refresh_in_minutes: 45)
    wipe_oauth_state!
    seed_oauth_credentials!
    @token_posts = []
    @session_tokens = []
    stub_oauth_refresh!
    @server.replace_client!
    install_session_factory!
  end

  teardown do
    wipe_oauth_state!
    restore_oauth_refresh!
  end

  test "valid token skips refresh" do
    store_token_payload!(access: "access-live", refresh: "refresh-1", expires_in: 3600)

    result = @server.instance_variable_get(:@client).status

    assert_equal 1, result["tools"]
    assert_empty @token_posts
    assert_equal [ "access-live" ], @session_tokens
  end

  test "expiring token refreshes proactively before the upstream call" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 30)

    result = @server.instance_variable_get(:@client).status

    assert_equal 1, result["tools"]
    assert_equal 1, @token_posts.size
    assert_equal "refresh_token", @token_posts.first["grant_type"]
    assert_equal "https://mcp.forecaster.biz", @token_posts.first["resource"]
    assert_equal [ "access-new" ], @session_tokens
    assert_equal "access-new", ENV["GENERIC_TOKEN"]
    assert_equal "refresh-1", ENV["GENERIC_REFRESH_TOKEN"]
    assert @server.oauth_token_hash["expires_at"].present?
    assert @server.oauth_token_hash["last_refresh_at"].present?
  end

  test "401 triggers one reactive refresh and retries the call" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 3600)
    attempts = 0
    install_session_factory!(on_open: lambda { |token|
      attempts += 1
      raise "unauthorized to make initialize requests" if attempts == 1 && token == "access-old"
    })

    result = @server.instance_variable_get(:@client).status

    assert_equal 1, result["tools"]
    assert_equal 1, @token_posts.size
    assert_equal 2, attempts
    assert_equal [ "access-old", "access-new" ], @session_tokens
  end

  test "refresh token rotation is persisted" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 10)
    @refresh_response = {
      "access_token" => "access-new",
      "refresh_token" => "refresh-2",
      "expires_in" => 3600,
    }

    @server.instance_variable_get(:@client).status

    assert_equal "refresh-2", ENV["GENERIC_REFRESH_TOKEN"]
    assert_equal "refresh-2", @server.credentials_hash["GENERIC_REFRESH_TOKEN"]
  end

  test "concurrent refresh with an expired token hits the token endpoint once" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 5)
    client = @server.instance_variable_get(:@client)
    posts = @token_posts
    gate = Queue.new
    entered = Queue.new
    original = Emcp::Servers::Generic::Oauth.method(:refresh_access_token)
    Emcp::Servers::Generic::Oauth.define_singleton_method(:refresh_access_token) do |**kwargs|
      entered << true
      gate.pop
      posts << {
        "grant_type" => "refresh_token",
        "refresh_token" => kwargs[:refresh_token],
        "client_id" => kwargs[:client_id],
        "resource" => kwargs[:resource],
      }
      {
        "access_token" => "access-new",
        "refresh_token" => "refresh-1",
        "expires_in" => 3600,
      }
    end

    threads = Array.new(4) { Thread.new { client.status } }
    entered.pop
    sleep 0.05
    assert_equal 0, entered.size, "only one refresh should enter the token endpoint"
    gate << true
    threads.each(&:join)

    assert_equal 1, posts.size
  ensure
    Emcp::Servers::Generic::Oauth.define_singleton_method(:refresh_access_token, original) if original
  end

  test "invalid_grant marks the instance as needing a new login" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 10)
    @refresh_error = Emcp::Servers::Generic::Oauth::InvalidGrant.new("HTTP 400: invalid_grant")

    status = @server.fetch_auth_status

    assert_equal false, status[:authenticated]
    assert_match(/reconnect with OAuth|invalid_grant/i, status[:error])
    assert_equal true, @server.oauth_token_hash["reauth_required"]
    assert_equal "access-old", ENV["GENERIC_TOKEN"]
    assert_equal "refresh-1", ENV["GENERIC_REFRESH_TOKEN"]
  end

  test "token endpoint 5xx keeps tokens and does not require reauth" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 10)
    @refresh_error = Emcp::Servers::Generic::Oauth::TransientError.new("HTTP 503: unavailable")

    ok = @server.refresh_service_token!

    assert_equal false, ok
    assert_equal "access-old", ENV["GENERIC_TOKEN"]
    assert_equal "refresh-1", ENV["GENERIC_REFRESH_TOKEN"]
    assert_nil @server.oauth_token_hash["reauth_required"]
    assert_match(/503|unavailable/i, @server.oauth_token_hash["last_refresh_error"].to_s)
  end

  test "after refresh a new MCP session is opened for tools/call" do
    store_token_payload!(access: "access-old", refresh: "refresh-1", expires_in: 10)
    sessions = 0
    install_session_factory!(on_open: lambda { |_token| sessions += 1 })

    client = @server.instance_variable_get(:@client)
    client.call_tool("ping", { "q" => "hi" })

    assert_equal 1, @token_posts.size
    assert_equal 1, sessions
    assert_equal [ "access-new" ], @session_tokens
  end

  test "emcp_service_info exposes refresh observability fields" do
    store_token_payload!(access: "access-live", refresh: "refresh-1", expires_in: 3600)
    @server.persist_oauth_token_payload!(
      @server.oauth_token_hash.merge(
        "last_refresh_at" => "2026-12-15T12:00:00Z",
        "last_refresh_error" => nil,
      ),
    )

    status = @server.fetch_auth_status

    assert_equal true, status[:authenticated]
    assert_equal true, status[:has_refresh_token]
    assert status[:token_expires_at].present?
    assert_equal "2026-12-15T12:00:00Z", status[:last_refresh_at]
  end

  test "missing refresh token is visible in status after oauth result" do
    body = {
      "access_token" => "access-only",
      "expires_in" => 1800,
      "token_type" => "Bearer",
    }
    @server.define_singleton_method(:auth_status) { |**_| { authenticated: true } }

    @server.apply_oauth_result!({ status: 200, body: body })
    @server.replace_client!
    install_session_factory!

    status = @server.fetch_auth_status

    assert_equal "access-only", ENV["GENERIC_TOKEN"]
    assert ENV["GENERIC_REFRESH_TOKEN"].to_s.empty?
    assert_match(/refresh_token/i, @server.oauth_token_hash["last_refresh_error"].to_s)
    assert_equal true, status[:authenticated]
    assert_equal false, status[:has_refresh_token]
  end

  private

  def seed_oauth_credentials!
    @server.persist_credentials!(
      "GENERIC_URL" => "https://mcp.forecaster.biz/mcp",
      "GENERIC_AUTH_TYPE" => "oauth",
      "GENERIC_TOKEN_IN" => "header",
      "GENERIC_TOKEN_KEY" => "Authorization",
      "GENERIC_OAUTH_CLIENT_ID" => "client_abc",
      "GENERIC_OAUTH_TOKEN_URL" => TOKEN_URL,
      "GENERIC_OAUTH_RESOURCE" => "https://mcp.forecaster.biz",
      "GENERIC_OAUTH_SCOPES" => "openid profile email offline_access",
      "GENERIC_OAUTH_TOKEN_AUTH_METHOD" => "none",
    )
  end

  def store_token_payload!(access:, refresh:, expires_in:)
    ENV["GENERIC_TOKEN"] = access
    ENV["GENERIC_REFRESH_TOKEN"] = refresh
    @server.persist_credentials!(
      "GENERIC_TOKEN" => access,
      "GENERIC_REFRESH_TOKEN" => refresh,
    )
    payload = {
      "access_token" => access,
      "refresh_token" => refresh,
      "expires_in" => expires_in,
      "expires_at" => (Time.now.utc + expires_in).iso8601,
      "issued_at" => Time.now.utc.iso8601,
    }
    @server.persist_oauth_token_payload!(payload)
    @server.replace_client!
    install_session_factory!
  end

  def install_session_factory!(on_open: nil)
    tokens = @session_tokens
    client = @server.instance_variable_get(:@client)
    client.instance_variable_set(:@session_factory, lambda { |options|
      header = options.dig(:headers, "Authorization").to_s
      token = header.sub(/\ABearer\s+/i, "")
      tokens << token
      on_open&.call(token)
      FakeSession.new
    })
  end

  def stub_oauth_refresh!
    @refresh_response = {
      "access_token" => "access-new",
      "expires_in" => 3600,
    }
    @refresh_error = nil
    posts = @token_posts
    test = self
    @original_refresh = Emcp::Servers::Generic::Oauth.method(:refresh_access_token)
    Emcp::Servers::Generic::Oauth.define_singleton_method(:refresh_access_token) do |**kwargs|
      raise test.instance_variable_get(:@refresh_error) if test.instance_variable_get(:@refresh_error)

      form = {
        "grant_type" => "refresh_token",
        "refresh_token" => kwargs[:refresh_token],
        "client_id" => kwargs[:client_id],
        "resource" => kwargs[:resource],
      }
      posts << form
      test.instance_variable_get(:@refresh_response)
    end
  end

  def restore_oauth_refresh!
    return unless @original_refresh

    Emcp::Servers::Generic::Oauth.define_singleton_method(:refresh_access_token, @original_refresh)
  end

  def wipe_oauth_state!
    path = @server.oauth_token_path
    File.delete(path) if File.file?(path)
    settings = @server.instance_settings_path
    File.delete(settings) if File.file?(settings)
    @server.clear_oauth_token_file!
    %w[
      GENERIC_URL GENERIC_AUTH_TYPE GENERIC_TOKEN_IN GENERIC_TOKEN_KEY GENERIC_TOKEN
      GENERIC_REFRESH_TOKEN GENERIC_OAUTH_CLIENT_ID GENERIC_OAUTH_CLIENT_SECRET
      GENERIC_OAUTH_TOKEN_URL GENERIC_OAUTH_AUTHORIZATION_URL GENERIC_OAUTH_RESOURCE
      GENERIC_OAUTH_SCOPES GENERIC_OAUTH_TOKEN_AUTH_METHOD GENERIC_TOKEN_REFRESH_MARGIN_SECONDS
    ].each { |key| ENV.delete(key) }
  end

  class FakeSession
    def tools
      [ { "name" => "ping", "description" => "Ping", "inputSchema" => { "type" => "object", "properties" => {} } } ]
    end

    def call_tool(name:, arguments:)
      { "content" => [ { "type" => "text", "text" => "pong:#{name}:#{arguments}" } ], "isError" => false }
    end

    def server_info
      { "serverInfo" => { "name" => "forecaster" } }
    end

    def close; end
  end
end

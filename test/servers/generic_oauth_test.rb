# frozen_string_literal: true

require "test_helper"
require "json"

class GenericOauthTest < ActiveSupport::TestCase
  class FakeOauth < Emcp::Servers::Generic::Oauth
    attr_reader :forms

    def initialize(responses)
      super(timeout: 5)
      @responses = responses
      @forms = []
    end

    private

    def http_request(method, url, json: nil, form: nil, headers: nil, raise_on_error:)
      @forms << form if form
      key = [ method.to_sym, url.to_s ]
      res = @responses[key]
      raise Error, "unstubbed #{method} #{url}" unless res

      if raise_on_error && !res.code.to_i.between?(200, 299)
        raise_http_error!(URI(url), res)
      end
      res
    end
  end

  setup do
    @mcp_url = "https://mcp.example.test/mcp"
    @resource_meta_url = "https://mcp.example.test/.well-known/oauth-protected-resource"
    @as_meta_url = "https://auth.example.test/.well-known/oauth-authorization-server"
    @token_url = "https://auth.example.test/token"
  end

  test "discover follows WWW-Authenticate resource_metadata" do
    oauth = FakeOauth.new({
      [ :get, @mcp_url ] => response(401, "", headers: {
        "www-authenticate" => "Bearer FAKESECRET_k1l2m3n4o5p6q7r8s9t0=\"#{@resource_meta_url}\"",
      }),
      [ :get, @resource_meta_url ] => response(200, {
        "resource" => "https://mcp.example.test",
        "authorization_servers" => [ "https://auth.example.test" ],
      }),
      [ :get, @as_meta_url ] => response(200, {
        "authorization_endpoint" => "https://auth.example.test/authorize",
        "token_endpoint" => "https://auth.example.test/token",
        "registration_endpoint" => "https://auth.example.test/register",
        "code_challenge_methods_supported" => [ "S256" ],
        "scopes_supported" => %w[openid profile email offline_access],
      }),
    })

    discovery = oauth.discover(@mcp_url)

    assert_equal "https://mcp.example.test", discovery["resource"]
    assert_equal "https://auth.example.test/authorize", discovery["authorization_endpoint"]
    assert_equal "https://auth.example.test/token", discovery["token_endpoint"]
    assert_equal "https://auth.example.test/register", discovery["registration_endpoint"]
    assert_includes discovery["scopes"], "offline_access"
  end

  test "discover adds offline_access when resource scopes omit it but the AS supports it" do
    oauth = FakeOauth.new({
      [ :get, @mcp_url ] => response(200, ""),
      [ :get, @resource_meta_url ] => response(200, {
        "resource" => "https://mcp.example.test",
        "authorization_servers" => [ "https://auth.example.test" ],
        "scopes_supported" => %w[openid profile],
      }),
      [ :get, @as_meta_url ] => response(200, {
        "authorization_endpoint" => "https://auth.example.test/authorize",
        "token_endpoint" => "https://auth.example.test/token",
        "scopes_supported" => %w[openid profile email offline_access],
      }),
    })

    discovery = oauth.discover(@mcp_url)

    assert_includes discovery["scopes"].split, "openid"
    assert_includes discovery["scopes"].split, "offline_access"
  end

  test "register_client posts a public PKCE client" do
    oauth = FakeOauth.new({
      [ :post, "https://auth.example.test/register" ] => response(201, {
        "client_id" => "client_abc",
        "token_endpoint_auth_method" => "none",
      }),
    })

    registration = oauth.register_client(
      registration_endpoint: "https://auth.example.test/register",
      redirect_uri: "http://localhost:3000/servers/generic/1/oauth_callback",
    )

    assert_equal "client_abc", registration["client_id"]
    assert_nil registration["client_secret"]
    assert_equal "none", registration["token_endpoint_auth_method"]
  end

  test "refresh_access_token posts grant_type refresh_token with resource" do
    oauth = FakeOauth.new({
      [ :post, @token_url ] => response(200, {
        "access_token" => "access-2",
        "refresh_token" => "refresh-2",
        "expires_in" => 3600,
      }),
    })

    body = oauth.refresh_access_token(
      token_endpoint: @token_url,
      refresh_token: "refresh-1",
      client_id: "client_abc",
      resource: "https://mcp.example.test",
    )

    assert_equal "access-2", body["access_token"]
    assert_equal "refresh_token", oauth.forms.last["grant_type"]
    assert_equal "https://mcp.example.test", oauth.forms.last["resource"]
    assert_equal "refresh-1", oauth.forms.last["refresh_token"]
  end

  test "refresh_access_token raises InvalidGrant for invalid_grant" do
    oauth = FakeOauth.new({
      [ :post, @token_url ] => response(400, {
        "error" => "invalid_grant",
        "error_description" => "refresh token expired",
      }),
    })

    error = assert_raises(Emcp::Servers::Generic::Oauth::InvalidGrant) do
      oauth.refresh_access_token(
        token_endpoint: @token_url,
        refresh_token: "stale",
        client_id: "client_abc",
      )
    end

    assert_match(/invalid_grant|refresh token expired/i, error.message)
  end

  test "refresh_access_token raises TransientError for 503" do
    oauth = FakeOauth.new({
      [ :post, @token_url ] => response(503, "unavailable"),
    })

    assert_raises(Emcp::Servers::Generic::Oauth::TransientError) do
      oauth.refresh_access_token(
        token_endpoint: @token_url,
        refresh_token: "refresh-1",
        client_id: "client_abc",
      )
    end
  end

  test "pkce challenge is S256 without padding" do
    verifier = "test-verifier"
    challenge = Emcp::Servers::Generic::Oauth.pkce_challenge(verifier)

    assert_equal Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false), challenge
    assert_no_match(/=/, challenge)
  end

  private

  def response(code, body, headers: {})
    payload = body.is_a?(String) ? body : JSON.generate(body)
    headers = headers.transform_keys { |key| key.to_s.downcase }
    res = Object.new
    res.define_singleton_method(:code) { code.to_s }
    res.define_singleton_method(:body) { payload }
    res.define_singleton_method(:[]) { |key| headers[key.to_s.downcase] }
    res
  end
end

# frozen_string_literal: true

require "test_helper"

class HostOauthProviderTest < ActiveSupport::TestCase
  setup do
    ENV["API_KEY_HMAC_SECRET_KEY"] ||= "test-api-key-hmac-secret"
    @user = users(:one)
    @provider = HostOauthProvider.new
  end

  test "issues an account token bound to the approving user" do
    client = @provider.register_client(
      "redirect_uris" => [ "https://chatgpt.com/aip/callback" ],
      "token_endpoint_auth_method" => "none",
      "client_name" => "test",
    )
    verifier = SecureRandom.hex(32)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    login_url = @provider.start_authorization(
      "client_id" => client["client_id"],
      "response_type" => "code",
      "redirect_uri" => "https://chatgpt.com/aip/callback",
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "abc",
    )
    assert_match %r{/mcp/auth\?state=}, login_url
    state = Rack::Utils.parse_query(URI.parse(login_url).query)["state"]

    redirect = @provider.authorize_login(state: state, user: @user)
    code = Rack::Utils.parse_query(URI.parse(redirect).query)["code"]
    tokens = @provider.token_request(
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => "https://chatgpt.com/aip/callback",
      "client_id" => client["client_id"],
      "code_verifier" => verifier,
    )

    payload = @provider.load_access_token(tokens[:access_token])
    assert_equal @user, payload[:user]
    assert_nil McpOauthProvider.new(mcp_server_for("hey")).load_access_token(tokens[:access_token])
  end
end

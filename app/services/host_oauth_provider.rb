# frozen_string_literal: true

# OAuth 2.1 for the account MCP at /mcp. Clients and login states are shared;
# the access token is bound to the user who approved the login.
class HostOauthProvider < McpOauthProvider
  def initialize
    super(Emcp::HostMcp.new(nil))
  end

  def scope
    "emcp:host"
  end

  def protected_resource_metadata
    super.merge(resource: issuer)
  end

  def start_authorization(params)
    client = @server.mcp_oauth_clients.find_by(client_id: params["client_id"].to_s)
    raise OAuthError.new(400, "invalid_request", "unknown client_id") unless client
    raise OAuthError.new(400, "unsupported_response_type", "response_type must be code") unless params["response_type"] == "code"

    redirect_uri = params["redirect_uri"].to_s
    redirect_uri = client.redirect_uris.first if redirect_uri.empty? && client.redirect_uris.one?
    unless client.redirect_uris.include?(redirect_uri)
      raise OAuthError.new(400, "invalid_request", "redirect_uri is missing or not registered")
    end

    challenge = params["code_challenge"].to_s
    raise OAuthError.new(400, "invalid_request", "code_challenge is required") if challenge.empty?
    unless params.fetch("code_challenge_method", "S256") == "S256"
      raise OAuthError.new(400, "invalid_request", "only PKCE S256 is supported")
    end

    login_state = SecureRandom.hex(24)
    @server.mcp_oauth_login_states.create!(
      state: login_state,
      client_id: client.client_id,
      redirect_uri: redirect_uri,
      code_challenge: challenge,
      client_state: params["state"].to_s,
      scope: params["scope"].presence || scope,
      expires_at: STATE_TTL.seconds.from_now,
    )
    "#{Emcp.public_url}/mcp/auth?state=#{URI.encode_www_form_component(login_state)}"
  end

  def authorize_login(state:, user:)
    state_row = @server.mcp_oauth_login_states.find_by(state: state)
    raise OAuthError.new(400, "invalid_request", "invalid state") unless state_row&.active?
    raise OAuthError.new(400, "invalid_request", "sign in required") if user.blank?

    client = @server.mcp_oauth_clients.find_by!(client_id: state_row.client_id)
    code = "emcp_#{SecureRandom.hex(16)}"
    @server.mcp_oauth_auth_codes.create!(
      mcp_oauth_client: client,
      user: user,
      code: code,
      redirect_uri: state_row.redirect_uri,
      code_challenge: state_row.code_challenge,
      scope: state_row.scope,
      expires_at: AUTH_CODE_TTL.seconds.from_now,
    )
    state_row.destroy!
    values = { code: code }
    values[:state] = state_row.client_state unless state_row.client_state.to_s.empty?
    append_query(state_row.redirect_uri, values)
  end

  def load_access_token(token)
    return nil if token.to_s.empty?

    if ApiKey::HMAC_SECRET_KEY.present?
      api_key = ApiKey.where(revoked_at: nil)
        .where("expires_at is NULL OR expires_at > ?", Time.zone.now)
        .find_by_token(token)
      if api_key && api_key.bearer.is_a?(User)
        return { subject: "api_key:#{api_key.id}", user: api_key.bearer, expires_at: nil }
      end
    end

    row = McpOauthAccessToken.active.where(mcp_server_id: nil).find_by(token: token)
    return nil unless row&.user

    client = row.mcp_oauth_client
    {
      subject: "operator",
      user: row.user,
      client_id: client.client_id,
      client_name: client.client_name,
      expires_at: row.expires_at.to_i,
    }
  end

  private

  def exchange_code(params)
    data = @server.mcp_oauth_auth_codes.find_by(code: params["code"].to_s)
    @token_user = data&.user
    raise OAuthError.new(400, "invalid_grant", "authorization code is not bound to a user") if data && @token_user.blank?

    super
  end

  def exchange_refresh(params)
    data = @server.mcp_oauth_refresh_tokens.find_by(token: params["refresh_token"].to_s)
    @token_user = data&.user
    super
  end

  def upsert_access_token(client, ttl:)
    record = super
    record.update!(user: @token_user) if @token_user && record.user_id != @token_user.id
    record
  end

  def upsert_refresh_token(client, ttl:, rotate:)
    record = super
    record.update!(user: @token_user) if @token_user && record.user_id != @token_user.id
    record
  end
end

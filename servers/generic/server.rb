# frozen_string_literal: true

require_relative "generic_client"
require_relative "oauth"

module Emcp
  module Servers
    module Generic
      class Server < ::McpServer
        server_id "generic"
        display_name "Generic"
        description "Proxy any remote MCP server into a context, with a token or MCP OAuth."
        version "0.3.0"
        ord(-1)
        oauth_token_retrieval true

        TOOL_CACHE_TTL = 60
        DEFAULT_REFRESH_MARGIN_SECONDS = 60

        def self.default_service_token_refresh_in_minutes = 45

        def instructions
          "This server forwards a remote MCP endpoint into EmCP so a Context can proxy it. " \
            "Authentication is either a static token / API key, or MCP OAuth (discovery, PKCE, " \
            "dynamic client registration when the remote supports it). " \
            "Remote tools stay disabled until allow_write is on for this instance, " \
            "because a generic proxy cannot tell which remote tools only read. " \
            "Point the URL at the remote MCP endpoint, for example https://wrks.it/mcp " \
            "or https://mcp.forecaster.biz/mcp."
        end

        def auth_help_content
          {
            title: "Connect a remote MCP",
            description: "EmCP calls the remote MCP over HTTP and publishes its tools on this instance. " \
                         "Use a static token when you have one (for example Wrks). Use OAuth when the " \
                         "remote answers 401 and advertises OAuth metadata (for example Forecaster).",
            steps: [
              "Paste the remote MCP URL (include the MCP path, for example https://mcp.forecaster.biz/mcp).",
              "Choose Token / API key or MCP OAuth.",
              "For a token: choose header or query, paste the token, then Save credentials.",
              "For OAuth: set Authentication to MCP OAuth, then Connect with OAuth on the same form. " \
                "EmCP uses the URL you typed, discovers the authorization server, and stores the access token.",
              "Use Refresh tools after the remote catalog changes. Turn on Allow write to forward tools.",
            ],
            note: "Tokens are stored with this instance. OAuth also keeps a refresh token when the " \
                  "provider issues one, and renews the access token before it expires or after a 401. " \
                  "Authorization uses Bearer for OAuth; token mode can use a custom header or query parameter.",
          }
        end

        def auth_fields
          [
            {
              name: "generic_url",
              label: "MCP URL",
              type: "text",
              required: true,
              help: "Remote MCP endpoint. Examples: https://wrks.it/mcp or https://mcp.forecaster.biz/mcp",
              env: "GENERIC_URL",
            },
            {
              name: "generic_auth_type",
              label: "Authentication",
              type: "select",
              required: true,
              options: [ [ "Token / API key", "token" ], [ "MCP OAuth", "oauth" ] ],
              default: "token",
              help: "Token for API keys. OAuth for remotes that challenge with WWW-Authenticate / protected resource metadata.",
              env: "GENERIC_AUTH_TYPE",
            },
            {
              name: "generic_token_in",
              label: "Send token",
              type: "select",
              required: false,
              options: [ [ "Header", "header" ], [ "Query string", "query" ] ],
              default: "header",
              help: "Token mode only. OAuth always sends Authorization: Bearer.",
              env: "GENERIC_TOKEN_IN",
            },
            {
              name: "generic_token_key",
              label: "Token key",
              type: "text",
              required: false,
              help: "Token mode only. Header or query name. Blank uses Authorization or api_key.",
              env: "GENERIC_TOKEN_KEY",
            },
            {
              name: "generic_token",
              label: "Token",
              type: "password",
              required: false,
              help: "Token mode: paste the API key. OAuth: filled by Connect with OAuth. Leave blank to keep the saved value.",
              env: "GENERIC_TOKEN",
            },
            {
              name: "generic_allow_write",
              label: "Allow write",
              type: "checkbox",
              help: "Forward the remote tools. They stay disabled until this is on.",
              value: -> { allow_write? ? "true" : "false" },
            },
          ]
        end

        def provider_oauth_submit_label = "Connect with OAuth"

        def provider_oauth_callback_help
          "EmCP registers this redirect URI through dynamic client registration when the remote " \
            "authorization server supports it. Keep the URL stable for this instance."
        end

        def auth_status_cache_ttl = 30

        def emcp_service_info
          load_credentials!
          status = @client.status
          {
            url: public_endpoint,
            tools: status["tools"],
            server: status["server"],
          }
        end

        def fetch_auth_status
          load_credentials!
          if oauth_mode? && oauth_reauth_required?
            return oauth_status_detail(
              authenticated: false,
              error: oauth_reauth_message,
            )
          end

          status = @client.status
          oauth_status_detail(
            authenticated: true,
            url: public_endpoint,
            auth_type: auth_mode,
            token_in: auth_mode == "oauth" ? "header" : (stored("GENERIC_TOKEN_IN").presence || "header"),
            token_key: auth_mode == "oauth" ? "Authorization" : stored("GENERIC_TOKEN_KEY").presence,
            oauth_resource: stored("GENERIC_OAUTH_RESOURCE").presence,
            tools: status["tools"],
            server: status["server"],
          )
        rescue Client::ReauthRequired => e
          record_oauth_reauth_required!(e.message)
          oauth_status_detail(authenticated: false, error: e.message)
        rescue StandardError => e
          oauth_status_detail(
            authenticated: false,
            url: public_endpoint.presence,
            auth_type: auth_mode,
            error: e.message,
          )
        end

        def apply_credentials(params)
          load_credentials!
          token = Emcp.sanitize_env_value(params["generic_token"])
          updates = {}
          assign_update(updates, "GENERIC_URL", params["generic_url"])
          assign_update(updates, "GENERIC_AUTH_TYPE", params["generic_auth_type"])
          assign_update(updates, "GENERIC_TOKEN_IN", params["generic_token_in"])
          if params.key?("generic_token_key")
            updates["GENERIC_TOKEN_KEY"] = Emcp.sanitize_env_value(params["generic_token_key"])
          end
          updates["GENERIC_TOKEN"] = token if token.present?

          effective_url = updates["GENERIC_URL"].presence || stored("GENERIC_URL")
          effective_auth = (updates["GENERIC_AUTH_TYPE"].presence || stored("GENERIC_AUTH_TYPE").presence || "token").downcase
          effective_token = updates["GENERIC_TOKEN"].presence || stored("GENERIC_TOKEN")
          raise "MCP URL is required" if effective_url.empty?
          raise "Authentication must be token or oauth" unless Client::AUTH_TYPES.include?(effective_auth)

          if effective_auth == "token"
            raise "Token is required" if effective_token.empty?

            apply_credentials_probe!(updates, rejection_message: "The remote MCP server rejected the token")
          else
            persist_credentials!(updates)
            replace_client!
            if effective_token.present?
              apply_credentials_probe!(
                {},
                rejection_message: "The remote MCP server rejected the OAuth access token",
              )
            end
          end

          if params.key?("generic_allow_write")
            update!(allow_write: ActiveModel::Type::Boolean.new.cast(params["generic_allow_write"]))
          end
          true
        ensure
          token = nil
        end

        def clear_credentials!
          clear_oauth_token_file!
          persist_credentials!(
            "GENERIC_URL" => nil,
            "GENERIC_AUTH_TYPE" => nil,
            "GENERIC_TOKEN_IN" => nil,
            "GENERIC_TOKEN_KEY" => nil,
            "GENERIC_TOKEN" => nil,
            "GENERIC_REFRESH_TOKEN" => nil,
            "GENERIC_OAUTH_CLIENT_ID" => nil,
            "GENERIC_OAUTH_CLIENT_SECRET" => nil,
            "GENERIC_OAUTH_TOKEN_URL" => nil,
            "GENERIC_OAUTH_AUTHORIZATION_URL" => nil,
            "GENERIC_OAUTH_RESOURCE" => nil,
            "GENERIC_OAUTH_SCOPES" => nil,
            "GENERIC_OAUTH_TOKEN_AUTH_METHOD" => nil,
          )
          replace_client!
        end

        def prepare_provider_oauth!(params)
          load_credentials!
          updates = {}
          assign_update(updates, "GENERIC_URL", params["generic_url"])
          updates["GENERIC_AUTH_TYPE"] = "oauth"
          updates["GENERIC_TOKEN_IN"] = "header"
          updates["GENERIC_TOKEN_KEY"] = "Authorization"
          persist_credentials!(updates) if updates.any?
          load_credentials!
          raise "MCP URL is required — save the URL above first, then Connect with OAuth" if stored("GENERIC_URL").empty?

          replace_client!
        end

        def oauth_call(callback_url:, state:)
          load_credentials!
          discovery = Oauth.discover(stored("GENERIC_URL"), timeout: timeout_seconds)
          methods = Array(discovery["code_challenge_methods"]).map(&:to_s)
          raise "Authorization server does not advertise S256 PKCE" if methods.any? && !methods.include?("S256")

          client_id = stored("GENERIC_OAUTH_CLIENT_ID")
          client_secret = stored("GENERIC_OAUTH_CLIENT_SECRET").presence
          auth_method = stored("GENERIC_OAUTH_TOKEN_AUTH_METHOD").presence
          if client_id.empty?
            raise "Remote authorization server has no registration_endpoint; paste a client id is not supported yet" if discovery["registration_endpoint"].blank?

            registration = Oauth.register_client(
              registration_endpoint: discovery["registration_endpoint"],
              redirect_uri: callback_url,
              timeout: timeout_seconds,
            )
            client_id = registration["client_id"]
            client_secret = registration["client_secret"]
            auth_method = registration["token_endpoint_auth_method"]
            persist_credentials!(
              "GENERIC_OAUTH_CLIENT_ID" => client_id,
              "GENERIC_OAUTH_CLIENT_SECRET" => client_secret,
              "GENERIC_OAUTH_TOKEN_AUTH_METHOD" => auth_method,
            )
          end

          persist_credentials!(
            "GENERIC_AUTH_TYPE" => "oauth",
            "GENERIC_TOKEN_IN" => "header",
            "GENERIC_TOKEN_KEY" => "Authorization",
            "GENERIC_OAUTH_TOKEN_URL" => discovery["token_endpoint"],
            "GENERIC_OAUTH_AUTHORIZATION_URL" => discovery["authorization_endpoint"],
            "GENERIC_OAUTH_RESOURCE" => discovery["resource"],
            "GENERIC_OAUTH_SCOPES" => discovery["scopes"],
            "GENERIC_OAUTH_TOKEN_AUTH_METHOD" => auth_method.presence || stored("GENERIC_OAUTH_TOKEN_AUTH_METHOD").presence || "none",
          )

          unless discovery["scopes"].to_s.split.include?("offline_access")
            Rails.logger.info("[#{activity_log_code}] oauth authorize scopes omit offline_access; refresh token may be unavailable")
          end

          code_verifier = Oauth.pkce_verifier
          query = {
            response_type: "code",
            client_id: client_id,
            redirect_uri: callback_url,
            scope: discovery["scopes"],
            state: state,
            code_challenge: Oauth.pkce_challenge(code_verifier),
            code_challenge_method: "S256",
            resource: discovery["resource"],
          }
          {
            authorization_url: "#{discovery["authorization_endpoint"]}?#{URI.encode_www_form(query)}",
            code_verifier: code_verifier,
            client_id: client_id,
            resource: discovery["resource"],
            token_endpoint: discovery["token_endpoint"],
          }
        end

        def oauth_exchange(callback_url:, params:, state_data: nil)
          load_credentials!
          state = stringify_state(state_data)
          code_verifier = state["code_verifier"].to_s
          raise "OAuth PKCE code_verifier missing from state" if code_verifier.empty?
          raise "OAuth callback did not include a code" if params["code"].to_s.empty?

          client_id = state["client_id"].presence || stored("GENERIC_OAUTH_CLIENT_ID")
          token_endpoint = state["token_endpoint"].presence || stored("GENERIC_OAUTH_TOKEN_URL")
          resource = state["resource"].presence || stored("GENERIC_OAUTH_RESOURCE")
          raise "OAuth client_id is missing" if client_id.empty?
          raise "OAuth token_endpoint is missing" if token_endpoint.empty?

          body = Oauth.exchange_code(
            token_endpoint: token_endpoint,
            redirect_uri: callback_url,
            code: params["code"],
            code_verifier: code_verifier,
            client_id: client_id,
            client_secret: stored("GENERIC_OAUTH_CLIENT_SECRET").presence,
            resource: resource.presence,
            token_endpoint_auth_method: stored("GENERIC_OAUTH_TOKEN_AUTH_METHOD").presence,
            timeout: timeout_seconds,
          )
          { status: 200, body: body }
        end

        def apply_oauth_result!(result)
          if service_token_refresh_in_minutes.to_i <= 0
            update!(service_token_refresh_in_minutes: self.class.default_service_token_refresh_in_minutes)
          end
          persist_credentials!(
            "GENERIC_AUTH_TYPE" => "oauth",
            "GENERIC_TOKEN_IN" => "header",
            "GENERIC_TOKEN_KEY" => "Authorization",
          )
          body = enrich_oauth_token_body(oauth_result_body(result))
          unless Emcp.sanitize_env_value(body["refresh_token"]).present?
            body["last_refresh_error"] = "Authorization server did not return a refresh_token; reconnect will be required when the access token expires"
            Rails.logger.info("[#{activity_log_code}] oauth token response has no refresh_token")
          end
          store_oauth_token_payload!(
            body,
            rejection_message: "The remote MCP server rejected the OAuth access token",
          )
        end

        def configure_tools
          @client.tools.each { |tool| define_remote_tool(tool) }
        rescue Client::Error
          nil
        end

        def refresh_tools!
          load_credentials!
          @configured = false
          @tools = []
          @mcp_protocol_server = nil
          @tools_loaded_at = nil
          listed = @client.tools
          configure_once!
          {
            tools: listed.size,
            names: listed.map { |tool| tool["name"] },
          }
        end

        def refresh_service_token!
          load_credentials!
          return false unless oauth_mode?

          @client.refresh_access_token!(force: true)
        rescue Client::ReauthRequired => e
          record_oauth_reauth_required!(e.message)
          Rails.logger.info("[#{activity_log_code}] oauth token refresh requires reauth")
          false
        rescue Oauth::TransientError => e
          record_oauth_refresh_error!(e.message)
          Rails.logger.info("[#{activity_log_code}] oauth token refresh transient failure")
          false
        rescue StandardError => e
          record_oauth_refresh_error!(e.message)
          Rails.logger.info("[#{activity_log_code}] oauth token refresh failed")
          false
        end

        def service_token_refresh_enabled?
          super && oauth_mode?
        end

        def replace_client!
          @client = Client.new(
            on_token_refresh: method(:persist_refreshed_token!),
            token_expiring: method(:oauth_token_expiring?),
            refresh_margin_seconds: refresh_margin_seconds,
          )
          @configured = false
          @tools = []
          @mcp_protocol_server = nil
          @tools_loaded_at = nil
        end

        def credential_env_keys
          %w[
            GENERIC_URL
            GENERIC_AUTH_TYPE
            GENERIC_TOKEN_IN
            GENERIC_TOKEN_KEY
            GENERIC_TOKEN
            GENERIC_REFRESH_TOKEN
            GENERIC_OAUTH_CLIENT_ID
            GENERIC_OAUTH_CLIENT_SECRET
            GENERIC_OAUTH_TOKEN_URL
            GENERIC_OAUTH_AUTHORIZATION_URL
            GENERIC_OAUTH_RESOURCE
            GENERIC_OAUTH_SCOPES
            GENERIC_OAUTH_TOKEN_AUTH_METHOD
          ]
        end

        def oauth_access_env = "GENERIC_TOKEN"
        def oauth_refresh_env = "GENERIC_REFRESH_TOKEN"

        private

        def configure_once!
          if @configured && @tools_loaded_at && Time.now - @tools_loaded_at < TOOL_CACHE_TTL
            return
          end

          @tools = []
          @resources = []
          @configured = false
          @mcp_protocol_server = nil
          super
          @tools_loaded_at = Time.now
        end

        def define_remote_tool(tool)
          name = tool["name"].to_s
          return if name.blank? || name == "emcp_service_info"
          return if tools.any? { |defined| defined.name == name }

          schema = tool["inputSchema"].is_a?(Hash) ? tool["inputSchema"] : { "type" => "object", "properties" => {} }
          define_tool(
            name: name,
            description: tool["description"].presence || "Remote MCP tool #{name}.",
            input_schema: schema,
            write: true,
          ) { |**arguments| forward_tool(name, arguments) }
        end

        def invoke_logged_tool(definition, arguments)
          return super if definition.name == "emcp_service_info"

          error = nil
          result = begin
            forward_tool(definition.name, arguments)
          rescue StandardError => e
            error = e
            nil
          end
          log_tool_activity(definition.name, arguments, result: result, error: error)
          raise error if error

          result
        end

        def forward_tool(name, arguments)
          payload = arguments.to_h.deep_stringify_keys
          body = @client.call_tool(name, payload)
          content = body.is_a?(Hash) ? body["content"] : nil
          if content.is_a?(Array)
            MCP::Tool::Response.new(
              content.map { |item| item.is_a?(Hash) ? item.deep_symbolize_keys : item },
              error: body["isError"] == true,
              structured_content: body["structuredContent"],
            )
          else
            api_response(body)
          end
        rescue Client::ReauthRequired => e
          record_oauth_reauth_required!(e.message)
          tool_error_response(e.message)
        rescue Client::Error => e
          tool_error_response(e.message)
        end

        def tool_error_response(message)
          MCP::Tool::Response.new(
            [ { type: "text", text: message.to_s } ],
            error: true,
          )
        end

        def persist_refreshed_token!(access_token:, refresh_token:, body:, duration_ms: nil)
          enriched = enrich_oauth_token_body(
            body,
            last_refresh_at: Time.now.utc.iso8601,
            clear_refresh_error: true,
          )
          persist_refreshed_oauth_token!(
            access_token: access_token,
            refresh_token: refresh_token,
            body: enriched,
          )
          Rails.logger.info("[#{activity_log_code}] oauth token refresh ok duration_ms=#{duration_ms.to_i}")
          schedule_service_token_refresh_job!
          true
        end

        def enrich_oauth_token_body(body, last_refresh_at: nil, clear_refresh_error: false)
          payload = body.to_h.transform_keys(&:to_s)
          now = Time.now.utc
          expires_in = payload["expires_in"].to_i
          if expires_in.positive?
            payload["expires_at"] = (now + expires_in).iso8601
          end
          payload["issued_at"] ||= now.iso8601
          payload["token_endpoint"] ||= stored("GENERIC_OAUTH_TOKEN_URL").presence
          payload["client_id"] ||= stored("GENERIC_OAUTH_CLIENT_ID").presence
          payload["resource"] ||= stored("GENERIC_OAUTH_RESOURCE").presence
          payload["scope"] ||= stored("GENERIC_OAUTH_SCOPES").presence
          payload["last_refresh_at"] = last_refresh_at if last_refresh_at
          if clear_refresh_error
            payload.delete("last_refresh_error")
            payload.delete("reauth_required")
          end
          payload.compact
        end

        def oauth_token_expiring?(margin_seconds)
          expires_at = oauth_token_expires_at
          return false unless expires_at

          expires_at <= (Time.now.utc + margin_seconds.to_i)
        end

        def oauth_token_expires_at
          raw = oauth_token_hash["expires_at"].presence
          return unless raw

          Time.iso8601(raw.to_s).utc
        rescue ArgumentError, TypeError
          nil
        end

        def oauth_reauth_required?
          oauth_token_hash["reauth_required"] == true
        end

        def oauth_reauth_message
          oauth_token_hash["last_refresh_error"].presence ||
            "OAuth session requires a new login — reconnect with OAuth"
        end

        def record_oauth_reauth_required!(message)
          payload = oauth_token_hash.merge(
            "reauth_required" => true,
            "last_refresh_error" => Emcp.sanitize_env_value(message).presence || "reconnect with OAuth",
            "last_refresh_at" => Time.now.utc.iso8601,
          )
          persist_oauth_token_payload!(payload)
          invalidate_auth_status!
        end

        def record_oauth_refresh_error!(message)
          payload = oauth_token_hash.merge(
            "last_refresh_error" => Emcp.sanitize_env_value(message).presence || "refresh failed",
            "last_refresh_at" => Time.now.utc.iso8601,
          )
          persist_oauth_token_payload!(payload)
        end

        def oauth_status_detail(**fields)
          detail = fields.compact
          if oauth_mode?
            detail[:token_expires_at] = oauth_token_expires_at&.iso8601
            detail[:has_refresh_token] = stored(oauth_refresh_env).present?
            detail[:last_refresh_at] = oauth_token_hash["last_refresh_at"]
            detail[:last_refresh_error] = oauth_token_hash["last_refresh_error"]
            detail[:reauth_required] = oauth_reauth_required? || nil
          end
          detail.compact
        end

        def assign_update(updates, key, value)
          cleaned = Emcp.sanitize_env_value(value)
          updates[key] = cleaned if cleaned.present?
        end

        def stored(key)
          Emcp.sanitize_env_value(ENV[key])
        end

        def auth_mode
          value = stored("GENERIC_AUTH_TYPE").downcase
          Client::AUTH_TYPES.include?(value) ? value : "token"
        end

        def oauth_mode?
          auth_mode == "oauth"
        end

        def public_endpoint
          text = stored("GENERIC_URL")
          return if text.blank?

          uri = URI(text)
          return if uri.user
          uri.query = nil
          uri.fragment = nil
          uri.to_s
        rescue URI::InvalidURIError
          nil
        end

        def timeout_seconds
          value = Integer(ENV.fetch("GENERIC_TIMEOUT", "30"), exception: false)
          value.to_i.positive? ? value.to_i : 30
        end

        def refresh_margin_seconds
          value = Integer(ENV.fetch("GENERIC_TOKEN_REFRESH_MARGIN_SECONDS", DEFAULT_REFRESH_MARGIN_SECONDS.to_s), exception: false)
          value.to_i.positive? ? value.to_i : DEFAULT_REFRESH_MARGIN_SECONDS
        end

        def stringify_state(state_data)
          return {} unless state_data.is_a?(Hash)

          state_data.each_with_object({}) do |(key, value), memo|
            memo[key.to_s] = value
          end
        end
      end
    end
  end
end

Emcp.register_integration(Emcp::Servers::Generic::Server)

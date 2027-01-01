# frozen_string_literal: true

require "cgi"
require "uri"
require "event_stream_parser"
require_relative "streamable_http_transport"

module Emcp
  module Servers
    module Generic
      class Client
        class Error < StandardError; end
        class Unauthorized < Error; end
        class ReauthRequired < Error; end

        AUTH_TYPES = %w[token oauth].freeze
        TOKEN_LOCATIONS = %w[header query].freeze
        UNAUTHORIZED_PATTERN = /
          \bunauthorized\b |
          \bunauthenticated\b |
          \bauthentication\s+(?:failed|required)\b |
          \binvalid[_\s-]?token\b |
          \bexpired\b.*\btoken\b |
          \btoken\b.*\bexpired\b |
          \b401\b |
          www-authenticate
        /ix

        def initialize(
          session_factory: nil,
          url: nil,
          token: nil,
          auth_type: nil,
          token_in: nil,
          token_key: nil,
          timeout: nil,
          on_token_refresh: nil,
          token_expiring: nil,
          refresh_margin_seconds: nil
        )
          @session_factory = session_factory
          @url = url
          @token = token
          @auth_type = auth_type
          @token_in = token_in
          @token_key = token_key
          @timeout = timeout
          @on_token_refresh = on_token_refresh
          @token_expiring = token_expiring
          @refresh_margin_seconds = refresh_margin_seconds
          @refresh_mutex = Mutex.new
        end

        def status
          raise Error, "MCP URL is not configured" if endpoint.blank?
          raise Error, "Token is not configured" if secret.blank?

          with_session do |session|
            listed = normalize_tools(session.tools)
            { "tools" => listed.size, "server" => server_name(session.respond_to?(:server_info) ? session.server_info : nil) }
          end
        end

        def tools
          return [] unless ready?

          with_session { |session| normalize_tools(session.tools) }
        end

        def call_tool(name, arguments)
          raise Error, "MCP URL is not configured" if endpoint.blank?
          raise Error, "Token is not configured" if secret.blank?

          with_session do |session|
            response = session.call_tool(name: name, arguments: arguments)
            body = response.is_a?(Hash) ? (response["result"] || response) : response
            body.is_a?(Hash) ? body : { "content" => [ { "type" => "text", "text" => body.to_s } ] }
          end
        end

        def refresh_access_token!(force: false)
          return false unless oauth?

          before = secret
          @refresh_mutex.synchronize do
            if secret.present? && secret != before
              return true
            end
            return true if !force && !token_needs_refresh? && secret.present?

            perform_refresh_locked
          end
        end

        def ensure_fresh_access_token!
          return false unless oauth?
          return false unless token_needs_refresh?

          refresh_access_token!(force: false)
        rescue Oauth::TransientError
          false
        end

        private

        def ready?
          endpoint.present? && secret.present?
        end

        def oauth?
          auth_type == "oauth"
        end

        def with_session
          ensure_fresh_access_token!
          session = nil
          retried = false
          begin
            session = open_session
            yield session
          rescue ReauthRequired
            raise
          rescue StandardError, LoadError => e
            mapped = map_error(e)
            if oauth? && !retried && unauthorized?(mapped)
              begin
                refreshed = refresh_access_token!(force: true)
              rescue Oauth::TransientError => transient
                raise Error, "OAuth token refresh temporarily unavailable: #{redact(transient.message)}"
              end
              if refreshed
                retried = true
                close_session(session)
                session = nil
                retry
              end
            end
            raise mapped
          ensure
            close_session(session)
          end
        end

        def open_session
          options = request_options
          return @session_factory.call(options) if @session_factory

          transport = StreamableHttpTransport.new(url: options[:url], headers: options[:headers]) do |faraday|
            faraday.options.open_timeout = timeout_seconds
            faraday.options.timeout = timeout_seconds
          end
          session = MCP::Client.new(transport: transport)
          session.connect(client_info: { name: "eMCP", version: Emcp::VERSION })
          session
        end

        def request_options
          check_auth_type!
          uri = parsed_endpoint
          headers = { "User-Agent" => "eMCP" }
          token = secret
          if token.present?
            key = token_key
            if token_in == "query"
              uri.query = [ uri.query.presence, "#{CGI.escape(key)}=#{CGI.escape(token)}" ].compact.join("&")
            else
              headers[key] = header_value(key, token)
            end
          end
          { url: uri.to_s, headers: headers }
        end

        def perform_refresh_locked
          refresh = Emcp.sanitize_env_value(ENV["GENERIC_REFRESH_TOKEN"])
          token_url = Emcp.sanitize_env_value(ENV["GENERIC_OAUTH_TOKEN_URL"])
          client_id = Emcp.sanitize_env_value(ENV["GENERIC_OAUTH_CLIENT_ID"])
          if refresh.empty?
            raise ReauthRequired, "OAuth refresh token is missing — reconnect with OAuth"
          end
          if token_url.empty? || client_id.empty?
            raise ReauthRequired, "OAuth token endpoint or client id is missing — reconnect with OAuth"
          end

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          body = Oauth.refresh_access_token(
            token_endpoint: token_url,
            refresh_token: refresh,
            client_id: client_id,
            client_secret: Emcp.sanitize_env_value(ENV["GENERIC_OAUTH_CLIENT_SECRET"]).presence,
            resource: Emcp.sanitize_env_value(ENV["GENERIC_OAUTH_RESOURCE"]).presence,
            token_endpoint_auth_method: Emcp.sanitize_env_value(ENV["GENERIC_OAUTH_TOKEN_AUTH_METHOD"]).presence,
            timeout: timeout_seconds,
          )
          access = Emcp.sanitize_env_value(body["access_token"])
          raise Error, "OAuth refresh did not return an access_token" if access.empty?

          next_refresh = Emcp.sanitize_env_value(body["refresh_token"]).presence || refresh
          ENV["GENERIC_TOKEN"] = access
          ENV["GENERIC_REFRESH_TOKEN"] = next_refresh
          duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
          @on_token_refresh&.call(
            access_token: access,
            refresh_token: next_refresh,
            body: body,
            duration_ms: duration_ms,
          )
          true
        rescue Oauth::InvalidGrant => e
          raise ReauthRequired, "OAuth refresh rejected (invalid_grant) — reconnect with OAuth: #{redact(e.message)}"
        rescue Oauth::TransientError
          raise
        rescue Oauth::Error => e
          raise Error, "OAuth refresh failed: #{redact(e.message)}"
        end

        def token_needs_refresh?
          return false unless @token_expiring

          margin = refresh_margin_seconds
          @token_expiring.call(margin) == true
        rescue StandardError
          false
        end

        def refresh_margin_seconds
          value = @refresh_margin_seconds
          value = Integer(ENV.fetch("GENERIC_TOKEN_REFRESH_MARGIN_SECONDS", "60"), exception: false) if value.nil?
          value.to_i.positive? ? value.to_i : 60
        end

        def parsed_endpoint
          text = endpoint
          raise Error, "MCP URL is not configured" if text.blank?

          uri = URI(text)
          unless %w[http https].include?(uri.scheme) && uri.host.present?
            raise Error, "MCP URL must be an http or https URL"
          end
          raise Error, "Put the token in the token field, not in the URL" if uri.user.present?

          uri
        end

        def check_auth_type!
          return if AUTH_TYPES.include?(auth_type)

          raise Error, "Authentication type must be token or oauth"
        end

        def header_value(key, token)
          raise Error, "Token contains invalid characters" if token.match?(/[\r\n]/)

          token = token.sub(/\AAuthorization:\s*/i, "")
          return token unless key.casecmp("authorization").zero?
          return token if token.match?(/\ABearer\s+\S/i)

          "Bearer #{token}"
        end

        def endpoint
          raw(@url, "GENERIC_URL")
        end

        def secret
          raw(@token, "GENERIC_TOKEN")
        end

        def auth_type
          value = raw(@auth_type, "GENERIC_AUTH_TYPE").downcase
          value.presence || "token"
        end

        def token_in
          return "header" if auth_type == "oauth"

          value = raw(@token_in, "GENERIC_TOKEN_IN").downcase
          value = "header" if value.blank?
          raise Error, "Token location must be header or query" unless TOKEN_LOCATIONS.include?(value)

          value
        end

        def token_key
          return "Authorization" if auth_type == "oauth"

          value = raw(@token_key, "GENERIC_TOKEN_KEY")
          value = token_in == "query" ? "api_key" : "Authorization" if value.blank?
          unless value.match?(/\A[A-Za-z0-9_.-]{1,64}\z/)
            raise Error, "Token key must be letters, numbers, dot, underscore, or hyphen"
          end

          value
        end

        def raw(override, env_key)
          Emcp.sanitize_env_value(override.nil? ? ENV[env_key] : override)
        end

        def normalize_tools(list)
          Array(list).filter_map do |tool|
            if tool.is_a?(Hash)
              name = tool["name"].to_s
              next if name.blank?

              schema = tool["inputSchema"]
              schema = { "type" => "object", "properties" => {} } unless schema.is_a?(Hash)
              { "name" => name, "description" => tool["description"].to_s, "inputSchema" => schema }
            elsif tool.respond_to?(:name)
              name = tool.name.to_s
              next if name.blank?

              schema = tool.respond_to?(:input_schema) ? tool.input_schema : nil
              schema = { "type" => "object", "properties" => {} } unless schema.is_a?(Hash)
              { "name" => name, "description" => tool.description.to_s, "inputSchema" => schema }
            end
          end
        end

        def server_name(info)
          return if info.blank?

          data = info.respond_to?(:deep_stringify_keys) ? info.deep_stringify_keys : info.to_h
          data.dig("serverInfo", "name")
        end

        def close_session(session)
          return unless session

          if session.respond_to?(:close)
            session.close
          elsif session.respond_to?(:transport) && session.transport.respond_to?(:close)
            session.transport.close
          end
        rescue StandardError
          nil
        end

        def map_error(error)
          return error if error.is_a?(Error)

          message = redact(error.message)
          if unauthorized_message?(message) || unauthorized_status?(error)
            Unauthorized.new(message)
          else
            Error.new(message)
          end
        end

        def unauthorized?(error)
          error.is_a?(Unauthorized) || unauthorized_message?(error.message)
        end

        def unauthorized_message?(message)
          message.to_s.match?(UNAUTHORIZED_PATTERN)
        end

        def unauthorized_status?(error)
          status = error.respond_to?(:response) ? error.response&.status : nil
          status = error.response_status if status.nil? && error.respond_to?(:response_status)
          status.to_i == 401
        rescue StandardError
          false
        end

        def redact(message)
          text = message.to_s
          [ secret, Emcp.sanitize_env_value(ENV["GENERIC_REFRESH_TOKEN"]) ].each do |token|
            next if token.blank?

            text = text.gsub(token, "[redacted]").gsub(CGI.escape(token), "[redacted]")
          end
          text
        end

        def timeout_seconds
          value = @timeout || Integer(ENV.fetch("GENERIC_TIMEOUT", "30"), exception: false)
          value.to_i.positive? ? value.to_i : 30
        end
      end
    end
  end
end

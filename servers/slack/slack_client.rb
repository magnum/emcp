# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "uri"

module Emcp
  module Servers
    module Slack
      class Client
        API_BASE = "https://slack.com/api"
        AUTHORIZE_URL = "https://slack.com/oauth/v2/authorize"
        METHOD_PATTERN = /\A[a-z][a-zA-Z0-9]*(?:\.[A-Za-z][A-Za-z0-9]*)+\z/
        BLOCKED_METHODS = %w[oauth.access oauth.v2.access oauth.v2.exchange].freeze
        SAFE_RESPONSE_HEADERS = %w[content-type retry-after x-slack-req-id].freeze

        class Error < StandardError; end

        def initialize(
          token: nil,
          refresh_token: nil,
          client_id: nil,
          client_secret: nil,
          timeout: ENV.fetch("SLACK_TIMEOUT", "30").to_i,
          max_chars: ENV.fetch("EMCP_MAX_CHARS", "12000").to_i,
          on_token_refresh: nil
        )
          @token_override = token
          @refresh_token = refresh_token
          @client_id = client_id
          @client_secret = client_secret
          @timeout = timeout.positive? ? timeout : 30
          @max_chars = max_chars.positive? ? max_chars : 12_000
          @on_token_refresh = on_token_refresh
          @refresh_mutex = Mutex.new
        end

        def call(method, arguments = {}, raise_on_error: true, retrying: false)
          name = method.to_s.strip
          validate_method!(name)
          token = access_token
          raise Error, "Slack user token is not configured" if token.empty?
          raise Error, "arguments must be a JSON object" unless arguments.nil? || arguments.is_a?(Hash)

          uri = URI("#{API_BASE}/#{name}")
          request = Net::HTTP::Post.new(uri)
          request["Accept"] = "application/json"
          request["Authorization"] = "Bearer #{token}"
          request["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8"
          request.body = URI.encode_www_form(form_fields(arguments || {}))

          response = perform(uri, request)
          body = parse_body(response)
          if token_rejected?(response, body) && !retrying && refresh_access_token!
            return call(name, arguments, raise_on_error: raise_on_error, retrying: true)
          end
          if rate_limited?(response, body) && !retrying
            wait = retry_after_seconds(response)
            sleep(wait) if wait.positive?
            return call(name, arguments, raise_on_error: raise_on_error, retrying: true)
          end

          result = response_result(response, body)
          if raise_on_error && slack_failed?(response, body)
            raise Error, slack_error_message(name, result)
          end
          result
        rescue Timeout::Error, SocketError, SystemCallError => e
          raise Error, "Slack request failed: #{e.message}"
        end

        def refresh_access_token!
          @refresh_mutex.synchronize do
            refresh = Emcp.sanitize_env_value(@refresh_token.nil? ? ENV["SLACK_REFRESH_TOKEN"] : @refresh_token)
            return false if refresh.empty?

            body = token_request(
              grant_type: "refresh_token",
              refresh_token: refresh,
            )

            normalized = self.class.normalize_token_payload(body)
            access = Emcp.sanitize_env_value(normalized["access_token"])
            return false if access.empty?

            new_refresh = Emcp.sanitize_env_value(normalized["refresh_token"])
            new_refresh = refresh if new_refresh.empty?
            @token_override = access
            @refresh_token = new_refresh
            @on_token_refresh&.call(access_token: access, refresh_token: new_refresh, body: normalized)
            true
          end
        rescue Error
          false
        end

        def exchange_authorization_code(callback_url:, code:)
          body = token_request(
            grant_type: "authorization_code",
            code: code,
            redirect_uri: callback_url,
          )
          normalized = self.class.normalize_token_payload(body)
          access = Emcp.sanitize_env_value(normalized["access_token"])
          raise Error, "Slack did not return a user token. Add the user scopes and authorize again." if access.empty?
          raise Error, "Slack returned a bot token instead of a user token" unless access.start_with?("xoxp-", "xoxe.xoxp-")

          { status: 200, body: normalized }
        end

        def self.authorization_url(callback_url:, state:, scopes:, team_id: nil, client_id: nil)
          query = {
            client_id: Emcp.sanitize_env_value(client_id.nil? ? ENV["SLACK_CLIENT_ID"] : client_id),
            user_scope: scopes,
            redirect_uri: callback_url,
            state: state,
          }
          team = team_id.to_s.strip
          query[:team] = team if team.present?
          "#{AUTHORIZE_URL}?#{URI.encode_www_form(query)}"
        end

        def self.normalize_token_payload(body)
          payload = body.to_h.transform_keys(&:to_s)
          user = payload["authed_user"].is_a?(Hash) ? payload["authed_user"].transform_keys(&:to_s) : {}
          access = Emcp.sanitize_env_value(user["access_token"])
          access = Emcp.sanitize_env_value(payload["access_token"]) if access.empty?
          refresh = Emcp.sanitize_env_value(user["refresh_token"])
          refresh = Emcp.sanitize_env_value(payload["refresh_token"]) if refresh.empty?
          payload["access_token"] = access
          payload["refresh_token"] = refresh if refresh.present?
          payload["token_type"] = user["token_type"].presence || payload["token_type"]
          payload
        end

        def self.read_method?(method)
          name = method.to_s
          return false unless name.match?(METHOD_PATTERN)
          return false if BLOCKED_METHODS.include?(name)
          return true if name.start_with?("search.")

          tail = name.split(".").last
          %w[info list history replies members get test search lookup lookupByEmail presence identity getPermalink].include?(tail)
        end

        private

        def validate_method!(name)
          raise Error, "Slack method is not valid" unless name.match?(METHOD_PATTERN)
          raise Error, "Slack method #{name} cannot be called from MCP" if BLOCKED_METHODS.include?(name)
        end

        def form_fields(arguments)
          arguments.each_with_object({}) do |(key, value), fields|
            next if value.nil?

            fields[key.to_s] = case value
            when Hash, Array then JSON.generate(value)
            else value.to_s
            end
          end
        end

        def token_request(form)
          client_id = Emcp.sanitize_env_value(@client_id.nil? ? ENV["SLACK_CLIENT_ID"] : @client_id)
          client_secret = Emcp.sanitize_env_value(@client_secret.nil? ? ENV["SLACK_CLIENT_SECRET"] : @client_secret)
          raise Error, "SLACK_CLIENT_ID is required" if client_id.empty?
          raise Error, "SLACK_CLIENT_SECRET is required" if client_secret.empty?

          uri = URI("#{API_BASE}/oauth.v2.access")
          request = Net::HTTP::Post.new(uri)
          request["Accept"] = "application/json"
          request["Content-Type"] = "application/x-www-form-urlencoded"
          request["Authorization"] = "Basic #{Base64.strict_encode64("#{client_id}:#{client_secret}")}"
          request.body = URI.encode_www_form(form.reject { |_, value| value.nil? || value.to_s.empty? })
          response = perform(uri, request)
          body = parse_body(response)
          unless body.is_a?(Hash) && body["ok"] == true
            detail = body.is_a?(Hash) ? body["error"].to_s : "HTTP #{response.code}"
            raise Error, "Slack OAuth failed: #{detail.presence || "unknown error"}"
          end

          body
        end

        def perform(uri, request)
          Net::HTTP.start(
            uri.host,
            uri.port,
            use_ssl: true,
            open_timeout: @timeout,
            read_timeout: @timeout,
            write_timeout: @timeout,
          ) { |http| http.request(request) }
        end

        def access_token
          raw = @token_override.nil? ? ENV["SLACK_TOKEN"] : @token_override
          Emcp.sanitize_env_value(raw)
        end

        def parse_body(response)
          raw = response.body.to_s
          return {} if raw.empty?

          JSON.parse(raw)
        rescue JSON::ParserError
          raw
        end

        def token_rejected?(response, body)
          return true if response.code.to_i == 401
          return false unless body.is_a?(Hash)

          %w[invalid_auth token_expired token_revoked not_authed].include?(body["error"].to_s)
        end

        def rate_limited?(response, body)
          response.code.to_i == 429 || (body.is_a?(Hash) && body["error"].to_s == "ratelimited")
        end

        def retry_after_seconds(response)
          seconds = response["retry-after"].to_i
          seconds = 1 if seconds <= 0
          [ seconds, 5 ].min
        end

        def slack_failed?(response, body)
          return true unless response.is_a?(Net::HTTPSuccess)
          body.is_a?(Hash) && body["ok"] == false
        end

        def slack_error_message(method, result)
          body = result[:body]
          detail = if body.is_a?(Hash)
            [ body["error"], body["needed"], body["provided"] ].compact.join(" ")
          else
            body.to_s
          end
          "Slack API #{method} failed: #{detail}".strip
        end

        def response_result(response, body)
          serialized = body.is_a?(String) ? body : JSON.generate(body)
          truncated = serialized.length > @max_chars
          parsed = if truncated
            "#{serialized[0, @max_chars]}...[truncated]"
          else
            body
          end
          {
            status: response.code.to_i,
            headers: response.each_header.to_h.slice(*SAFE_RESPONSE_HEADERS),
            body: parsed,
          }
        end
      end
    end
  end
end

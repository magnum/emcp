# frozen_string_literal: true

require "base64"
require "cgi"
require "digest"
require "json"
require "net/http"
require "uri"

module Emcp
  module Servers
    module Generic
      # MCP OAuth 2.1 helpers: protected-resource discovery, DCR, PKCE, token refresh.
      class Oauth
        class Error < StandardError; end

        USER_AGENT = "EmCP"
        DEFAULT_SCOPES = "openid profile email offline_access"

        def self.discover(mcp_url, timeout: 30)
          new(timeout: timeout).discover(mcp_url)
        end

        def self.register_client(registration_endpoint:, redirect_uri:, timeout: 30)
          new(timeout: timeout).register_client(
            registration_endpoint: registration_endpoint,
            redirect_uri: redirect_uri,
          )
        end

        def self.exchange_code(**kwargs)
          new(timeout: kwargs.delete(:timeout) || 30).exchange_code(**kwargs)
        end

        def self.refresh_access_token(**kwargs)
          new(timeout: kwargs.delete(:timeout) || 30).refresh_access_token(**kwargs)
        end

        def initialize(timeout: 30)
          @timeout = timeout.to_i.positive? ? timeout.to_i : 30
        end

        def discover(mcp_url)
          endpoint = parse_http_url!(mcp_url)
          metadata_url = resource_metadata_url_from_challenge(endpoint) ||
            well_known_resource_metadata_url(endpoint)
          resource_meta = fetch_json(metadata_url)
          resource = Emcp.sanitize_env_value(resource_meta["resource"]).presence ||
            canonical_resource(endpoint)
          auth_servers = Array(resource_meta["authorization_servers"]).map { |item| item.to_s.strip }.reject(&:empty?)
          raise Error, "Remote MCP OAuth metadata did not list authorization_servers" if auth_servers.empty?

          issuer = auth_servers.first
          as_meta = fetch_json(authorization_server_metadata_url(issuer))
          authorization_endpoint = Emcp.sanitize_env_value(as_meta["authorization_endpoint"])
          token_endpoint = Emcp.sanitize_env_value(as_meta["token_endpoint"])
          registration_endpoint = Emcp.sanitize_env_value(as_meta["registration_endpoint"])
          raise Error, "Authorization server is missing authorization_endpoint" if authorization_endpoint.empty?
          raise Error, "Authorization server is missing token_endpoint" if token_endpoint.empty?

          scopes = scopes_from(resource_meta, as_meta)
          {
            "mcp_url" => endpoint.to_s,
            "resource" => resource,
            "resource_metadata_url" => metadata_url.to_s,
            "authorization_server" => issuer,
            "authorization_endpoint" => authorization_endpoint,
            "token_endpoint" => token_endpoint,
            "registration_endpoint" => registration_endpoint.presence,
            "scopes" => scopes,
            "code_challenge_methods" => Array(as_meta["code_challenge_methods_supported"]),
            "token_endpoint_auth_methods" => Array(as_meta["token_endpoint_auth_methods_supported"]),
          }
        end

        def register_client(registration_endpoint:, redirect_uri:)
          endpoint = Emcp.sanitize_env_value(registration_endpoint)
          redirect = Emcp.sanitize_env_value(redirect_uri)
          raise Error, "registration_endpoint is required" if endpoint.empty?
          raise Error, "redirect_uri is required" if redirect.empty?

          body = {
            "client_name" => "EmCP",
            "client_uri" => Emcp.public_url,
            "redirect_uris" => [ redirect ],
            "grant_types" => [ "authorization_code", "refresh_token" ],
            "response_types" => [ "code" ],
            "token_endpoint_auth_method" => "none",
            "application_type" => "web",
          }
          response = request_json(:post, endpoint, json: body)
          client_id = Emcp.sanitize_env_value(response["client_id"])
          raise Error, "Dynamic client registration did not return client_id" if client_id.empty?

          {
            "client_id" => client_id,
            "client_secret" => Emcp.sanitize_env_value(response["client_secret"]).presence,
            "token_endpoint_auth_method" => Emcp.sanitize_env_value(response["token_endpoint_auth_method"]).presence || "none",
          }
        end

        def exchange_code(token_endpoint:, redirect_uri:, code:, code_verifier:, client_id:, client_secret: nil, resource: nil)
          form = {
            "grant_type" => "authorization_code",
            "code" => code.to_s,
            "redirect_uri" => redirect_uri.to_s,
            "code_verifier" => code_verifier.to_s,
            "client_id" => client_id.to_s,
          }
          form["resource"] = resource.to_s if resource.present?
          form["client_secret"] = client_secret.to_s if client_secret.present?
          request_json(:post, token_endpoint, form: form)
        end

        def refresh_access_token(token_endpoint:, refresh_token:, client_id:, client_secret: nil, resource: nil)
          form = {
            "grant_type" => "refresh_token",
            "refresh_token" => refresh_token.to_s,
            "client_id" => client_id.to_s,
          }
          form["resource"] = resource.to_s if resource.present?
          form["client_secret"] = client_secret.to_s if client_secret.present?
          request_json(:post, token_endpoint, form: form)
        end

        def self.pkce_verifier
          SecureRandom.urlsafe_base64(64).delete("=")
        end

        def self.pkce_challenge(verifier)
          Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
        end

        private

        def resource_metadata_url_from_challenge(endpoint)
          response = http_request(:get, endpoint, raise_on_error: false)
          return unless response.code.to_i == 401

          header = response["www-authenticate"].to_s
          match = header.match(/resource_metadata=(?:"([^"]+)"|([^\s,]+))/i)
          return unless match

          raw = match[1].presence || match[2].presence
          return if raw.blank?

          parse_http_url!(CGI.unescape(raw)).to_s
        rescue Error
          nil
        end

        def well_known_resource_metadata_url(endpoint)
          path = endpoint.path.to_s
          path = "" if path == "/"
          candidates = []
          candidates << "#{endpoint.scheme}://#{endpoint.host}#{port_suffix(endpoint)}/.well-known/oauth-protected-resource#{path}"
          candidates << "#{endpoint.scheme}://#{endpoint.host}#{port_suffix(endpoint)}/.well-known/oauth-protected-resource"
          candidates.uniq.each do |url|
            fetch_json(url)
            return url
          rescue Error
            next
          end
          raise Error, "Could not discover OAuth protected resource metadata for #{endpoint}"
        end

        def authorization_server_metadata_url(issuer)
          uri = parse_http_url!(issuer)
          path = uri.path.to_s
          path = "" if path == "/"
          if path.empty?
            "#{uri.scheme}://#{uri.host}#{port_suffix(uri)}/.well-known/oauth-authorization-server"
          else
            "#{uri.scheme}://#{uri.host}#{port_suffix(uri)}/.well-known/oauth-authorization-server#{path}"
          end
        end

        def scopes_from(resource_meta, as_meta)
          from_resource = Array(resource_meta["scopes_supported"]).map(&:to_s).reject(&:empty?)
          return from_resource.join(" ") if from_resource.any?

          supported = Array(as_meta["scopes_supported"]).map(&:to_s)
          chosen = DEFAULT_SCOPES.split.reject { |scope| supported.any? && !supported.include?(scope) }
          chosen = supported & %w[openid profile email offline_access] if chosen.empty? && supported.any?
          chosen = DEFAULT_SCOPES.split if chosen.empty?
          chosen.join(" ")
        end

        def canonical_resource(endpoint)
          uri = endpoint.dup
          uri.path = "" if uri.path == "/"
          uri.query = nil
          uri.fragment = nil
          uri.to_s.sub(%r{/\z}, "")
        end

        def fetch_json(url)
          request_json(:get, url)
        end

        def request_json(method, url, json: nil, form: nil)
          response = http_request(method, url, json: json, form: form, raise_on_error: true)
          parse_json_body(response.body)
        end

        def http_request(method, url, json: nil, form: nil, raise_on_error:)
          uri = parse_http_url!(url)
          request = case method.to_sym
                    when :get then Net::HTTP::Get.new(uri)
                    when :post then Net::HTTP::Post.new(uri)
                    else raise Error, "Unsupported HTTP method #{method}"
          end
          request["User-Agent"] = USER_AGENT
          request["Accept"] = "application/json"
          if json
            request["Content-Type"] = "application/json"
            request.body = JSON.generate(json)
          elsif form
            request["Content-Type"] = "application/x-www-form-urlencoded"
            request.body = URI.encode_www_form(form)
          end

          response = Net::HTTP.start(
            uri.host,
            uri.port,
            use_ssl: uri.scheme == "https",
            open_timeout: @timeout,
            read_timeout: @timeout,
          ) { |http| http.request(request) }

          if raise_on_error && !response.code.to_i.between?(200, 299)
            detail = response.body.to_s[0, 300]
            raise Error, "HTTP #{response.code} from #{uri}: #{detail}"
          end
          response
        rescue Error
          raise
        rescue StandardError => e
          raise Error, e.message
        end

        def parse_json_body(raw)
          text = raw.to_s
          return {} if text.strip.empty?

          parsed = JSON.parse(text)
          raise Error, "Expected a JSON object" unless parsed.is_a?(Hash)

          parsed
        rescue JSON::ParserError => e
          raise Error, "Invalid JSON: #{e.message}"
        end

        def parse_http_url!(value)
          text = Emcp.sanitize_env_value(value)
          raise Error, "URL is required" if text.empty?

          uri = URI(text)
          unless %w[http https].include?(uri.scheme) && uri.host.present?
            raise Error, "URL must be http or https"
          end

          uri
        rescue URI::InvalidURIError => e
          raise Error, e.message
        end

        def port_suffix(uri)
          return "" if uri.port.nil? || uri.port == uri.default_port

          ":#{uri.port}"
        end
      end
    end
  end
end

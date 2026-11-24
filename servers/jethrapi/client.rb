# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "securerandom"
require "uri"

module Emcp
  module Servers
    module JethrApi
      class Client
        PRODUCTION_ORIGIN = "https://backend.jethr.com"
        DEMO_ORIGIN = "https://api.demo.jethr.com/backend"

        class Error < StandardError; end

        def initialize(timeout: ENV.fetch("JETHR_TIMEOUT", "30").to_i, http: nil)
          @timeout = timeout.positive? ? timeout : 30
          @http = http
        end

        def probe
          request("GET", "/public-api/v1/employees/", query: { "page" => 1 })
        end

        def call(operation, arguments)
          args = arguments.to_h.transform_keys(&:to_s)
          path = operation["path"].gsub(/\{([^}]+)\}/) do
            key = Regexp.last_match(1)
            value = args[key]
            raise Error, "#{key} is required" if value.nil? || value.to_s.strip.empty?

            value
          end
          query = {}
          body = {}
          operation["fields"].each do |field|
            value = args[field["name"]]
            next if value.nil? || value == ""

            if field["in"] == "query"
              query[field["name"]] = value
            elsif field["in"] == "body"
              body[field["name"]] = value
            end
          end

          if operation["multipart"]
            return upload(path, filename: args["filename"], content_base64: args["content_base64"])
          end

          request(operation["method"], path, query: query, body: body.presence)
        end

        def request(method, path, query: {}, body: nil)
          token = Emcp.sanitize_env_value(ENV["JETHR_API_TOKEN"])
          raise Error, "JETHR_API_TOKEN is required" if token.empty?

          uri = endpoint(path, query)
          http_request = request_class(method).new(uri)
          http_request["Accept"] = "application/json"
          http_request["Authorization"] = "Bearer #{token}"
          if body
            http_request["Content-Type"] = "application/json"
            http_request.body = JSON.generate(body)
          end
          perform(uri, http_request)
        end

        private

        def upload(path, filename:, content_base64:)
          raise Error, "filename is required" if filename.to_s.strip.empty?
          raise Error, "content_base64 is required" if content_base64.to_s.strip.empty?

          token = Emcp.sanitize_env_value(ENV["JETHR_API_TOKEN"])
          raise Error, "JETHR_API_TOKEN is required" if token.empty?

          bytes = Base64.decode64(content_base64.to_s)
          raise Error, "file is empty" if bytes.empty?
          raise Error, "file is larger than 10 MB" if bytes.bytesize > 10 * 1024 * 1024

          uri = endpoint(path, {})
          boundary = "jethr#{SecureRandom.hex(12)}"
          http_request = Net::HTTP::Post.new(uri)
          http_request["Accept"] = "application/json"
          http_request["Authorization"] = "Bearer #{token}"
          http_request["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
          http_request.body = multipart_body(boundary, filename.to_s, bytes)
          perform(uri, http_request)
        end

        def multipart_body(boundary, filename, bytes)
          safe_name = filename.gsub(/["\r\n]/, "")
          [
            "--#{boundary}",
            %(Content-Disposition: form-data; name="file"; filename="#{safe_name}"),
            "Content-Type: application/octet-stream",
            "",
            bytes,
            "--#{boundary}--",
            "",
          ].join("\r\n")
        end

        def endpoint(path, query)
          base = Emcp.sanitize_env_value(ENV["JETHR_API_BASE_URL"])
          base = PRODUCTION_ORIGIN if base.empty?
          uri = URI.join("#{base.sub(%r{/\z}, "")}/", path.to_s.sub(%r{\A/+}, ""))
          values = query.to_h.reject { |_, value| value.nil? || value == "" }
          uri.query = URI.encode_www_form(values) unless values.empty?
          uri
        end

        def request_class(method)
          {
            "GET" => Net::HTTP::Get,
            "POST" => Net::HTTP::Post,
            "PATCH" => Net::HTTP::Patch,
            "PUT" => Net::HTTP::Put,
            "DELETE" => Net::HTTP::Delete,
          }.fetch(method.to_s.upcase)
        end

        def perform(uri, http_request)
          response = if @http
            @http.request(http_request)
          else
            Net::HTTP.start(
              uri.host,
              uri.port,
              use_ssl: uri.scheme == "https",
              open_timeout: @timeout,
              read_timeout: @timeout,
              write_timeout: @timeout,
            ) { |http| http.request(http_request) }
          end
          body = parse_body(response.body)
          status = response.code.to_i
          unless status.between?(200, 299)
            detail = body.is_a?(String) ? body : JSON.generate(body)
            raise Error, "Jethr API #{status}: #{detail}"
          end

          body
        rescue Timeout::Error, SocketError, SystemCallError => e
          raise Error, "Jethr request failed: #{e.message}"
        end

        def parse_body(raw)
          return {} if raw.nil? || raw.empty?

          JSON.parse(raw)
        rescue JSON::ParserError
          raw.to_s
        end
      end
    end
  end
end

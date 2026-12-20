# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "uri"

module Emcp
  module Servers
    module Synology
      class Error < StandardError
        attr_reader :code

        def initialize(message, code: nil)
          super(message)
          @code = code
        end
      end

      class SessionExpired < Error; end
      class NotFound < Error; end

      # DSM Web API client. Login is SYNO.API.Auth on auth.cgi. Everything else
      # goes to the cgi SYNO.API.Info advertises, or entry.cgi when discovery
      # is unavailable. A dead session (DSM 106, 107, 119) logs in once and
      # retries the call.
      class Client
        AUTH_VERSIONS = %w[7 6 3 2].freeze
        OTP_AUTH_VERSIONS = %w[6 7 3 2].freeze
        SESSION_EXPIRED = [ 106, 107, 119 ].freeze
        MISSING_API = [ 102, 103, 104 ].freeze
        ACCOUNT_ERRORS = [ 400, 401, 402, 403, 404 ].freeze
        SESSION_NAME = "webui"
        SESSION_TTL = 30.minutes
        FALLBACK_PATHS = {
          "SYNO.DownloadStation.Info" => "DownloadStation/info.cgi",
          "SYNO.DownloadStation.Statistic" => "DownloadStation/statistic.cgi",
        }.freeze
        ERROR_MESSAGES = {
          100 => "Unknown error",
          101 => "Invalid parameter",
          102 => "The requested API does not exist",
          103 => "The requested method does not exist",
          104 => "The requested version does not support the functionality",
          105 => "The logged-in session does not have permission",
          106 => "Session timeout",
          107 => "Session interrupted by a duplicate login",
          119 => "Invalid session",
          400 => "No such account or incorrect password",
          401 => "Account disabled",
          402 => "Permission denied",
          403 => "2-step verification code required",
          404 => "2-step verification failed",
          407 => "Blocked IP",
          408 => "No such file or directory",
          414 => "File already exists",
          418 => "Illegal name or path",
          419 => "Illegal file name",
          120 => "Download task not found",
        }.freeze
        SECRET_QUERY = /
          ((?:_sid|sid|session_id|otp_code|passwd|password|token|secret|synotoken|did|device_id)
          (?:=|%3[Dd]))([^&\s"']+)
        /x

        def initialize(transport: nil, cache: nil, sleeper: nil)
          @transport = transport
          @cache = transport ? nil : (cache || Rails.cache)
          @sleeper = sleeper || ->(seconds) { sleep(seconds) }
          @mutex = Mutex.new
          @paths = {}
          @session = nil
          @issued_device_id = nil
        end

        def issued_device_id
          @issued_device_id
        end

        def device_id
          @session&.dig(:device_id).presence || device_setting.presence
        end

        def base_url
          self.class.normalize_url(ENV["SYNOLOGY_URL"])
        end

        def self.normalize_url(raw)
          value = Emcp.sanitize_env_value(raw)
          raise Error, "SYNOLOGY_URL is required" if value.empty?
          unless value.match?(%r{\Ahttps?://}i)
            port = value[/:(\d+)\z/, 1]
            scheme = port == "5000" ? "http" : "https"
            value = "#{scheme}://#{value}"
          end
          uri = URI.parse(value)
          raise Error, "SYNOLOGY_URL needs a host" if uri.host.to_s.empty?

          uri.path = ""
          uri.query = nil
          uri.fragment = nil
          uri.user = nil
          uri.password = nil
          uri.to_s.chomp("/")
        rescue URI::InvalidURIError
          raise Error, "SYNOLOGY_URL is not a valid URL"
        end

        def logout!
          return if sid.blank?

          perform_form(
            "auth.cgi",
            {
              "api" => "SYNO.API.Auth",
              "version" => "7",
              "method" => "logout",
              "session" => SESSION_NAME,
              "_sid" => sid,
            },
          )
        rescue StandardError
          nil
        ensure
          @session = nil
          forget_cached_session
        end

        def describe_api(name)
          raise Error, "api must be a SYNO.* name" unless syno_name?(name)

          uri = endpoint("query.cgi", {
            "api" => "SYNO.API.Info",
            "version" => "1",
            "method" => "query",
            "query" => name,
          })
          raw = perform(method: :get, uri: uri, headers: json_headers)
          data = json_body(raw[:body])
          info = data.is_a?(Hash) ? data.dig("data", name) : nil
          raise Error, "API not found on this NAS: #{name}" unless info.is_a?(Hash)

          info
        end

        def call(api, method, version: 1, params: {}, post: false)
          with_session do
            raw = perform_api(api, method, version: version, params: params, post: post)
            parse_result(raw, api, method)
          end
        end

        def invoke(api, method, version: nil, params: {}, post: false)
          raise Error, "api must be a SYNO.* name" unless syno_name?(name = api.to_s)
          raise Error, "method is invalid" unless method.to_s.match?(/\A[A-Za-z][A-Za-z0-9_]*\z/)

          call(name, method.to_s, version: version.presence || 1, params: params, post: post)
        end

        def download_bytes(path, max_bytes:)
          with_session do
            raw = perform_api(
              "SYNO.FileStation.Download",
              "download",
              version: 2,
              params: { "path" => path, "mode" => "open" },
              post: false,
            )
            if json_payload?(raw)
              parse_result(raw, "SYNO.FileStation.Download", "download")
              raise Error, "Download returned JSON instead of a file"
            end

            bytes = raw[:body].to_s.b
            raise Error, "Downloaded content exceeds max_bytes=#{max_bytes}" if bytes.bytesize > max_bytes

            bytes
          end
        end

        def upload_file(directory, filename, bytes, overwrite:)
          with_session do
            boundary = "emcp#{SecureRandom.hex(12)}"
            uri = endpoint("entry.cgi", {
              "api" => "SYNO.FileStation.Upload",
              "version" => "2",
              "method" => "upload",
              "_sid" => sid,
            })
            raw = perform(
              method: :post,
              uri: uri,
              body: multipart_body(boundary, directory, filename, bytes, overwrite),
              headers: upload_headers(boundary),
            )
            parse_result(raw, "SYNO.FileStation.Upload", "upload")
          end
        end

        def missing_api?(error)
          error.is_a?(Error) && MISSING_API.include?(error.code)
        end

        def pause(seconds)
          @sleeper.call(seconds)
        end

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        private

        def with_session
          ensure_session!
          attempted = sid
          yield
        rescue SessionExpired
          relogin!(attempted)
          begin
            yield
          rescue SessionExpired => e
            raise Error.new(e.message, code: e.code)
          end
        end

        def ensure_session!
          return if sid.present?

          @mutex.synchronize do
            return if sid.present?

            cached = read_cache
            if cached
              @session = cached
              return
            end

            login!
          end
        end

        def relogin!(stale_sid)
          @mutex.synchronize do
            return if sid.present? && sid != stale_sid

            @session = nil
            @cache&.delete(cache_key)
            login!
          end
        end

        def login!
          user = username
          password = self.password
          raise Error, "SYNOLOGY_USERNAME is required" if user.empty?
          raise Error, "SYNOLOGY_PASSWORD is required" if password.empty?

          otp = otp_code
          device = device_setting
          versions = otp.present? && device.empty? ? OTP_AUTH_VERSIONS : AUTH_VERSIONS
          last = nil
          versions.each do |version|
            result = post_login(version, user, password, otp, device)
            if result[:success]
              store_session(result[:data], device)
              return
            end

            last = result
            break if ACCOUNT_ERRORS.include?(result[:code])
          end
          raise Error.new(login_failure(last), code: last&.dig(:code))
        ensure
          password = nil
        end

        def post_login(version, user, password, otp, device)
          form = {
            "api" => "SYNO.API.Auth",
            "version" => version,
            "method" => "login",
            "account" => user,
            "passwd" => password,
            "session" => SESSION_NAME,
            "format" => "sid",
            "enable_syno_token" => "yes",
          }
          if device.present?
            form["device_id"] = device
          elsif otp.present?
            form["otp_code"] = otp
            form["enable_device_token"] = "yes"
          end

          raw = perform_form("auth.cgi", form)
          return { success: false, code: nil } if raw.nil?

          if (300..399).cover?(raw[:status])
            raise Error, redirect_message("SYNO.API.Auth login", raw[:status])
          end

          data = json_body(raw[:body])
          return { success: false, code: nil } unless data.is_a?(Hash)
          return { success: true, data: data["data"] } if data["success"]

          code = integer_code(data.dig("error", "code"))
          { success: false, code: code }
        rescue Error
          raise
        rescue StandardError
          { success: false, code: nil }
        end

        def store_session(data, sent_device)
          payload = data.is_a?(Hash) ? data : {}
          session_id = payload["sid"].to_s
          raise Error, "SYNO.API.Auth login did not return a session" if session_id.empty?

          did = payload["did"].to_s.presence
          @issued_device_id = did
          @session = {
            sid: session_id,
            token: payload["synotoken"].to_s.presence,
            device_id: did || sent_device.presence,
          }
          write_cache
        end

        def perform_api(api, method, version:, params:, post:)
          form = {
            "api" => api,
            "version" => version.to_s,
            "method" => method,
            "_sid" => sid,
          }
          encode_params(params).each do |key, value|
            next if %w[api version method _sid].include?(key)

            form[key] = value
          end
          cgi = cgi_for(api)
          if post
            perform(
              method: :post,
              uri: endpoint(cgi),
              body: URI.encode_www_form(form),
              headers: post_headers,
            )
          else
            perform(method: :get, uri: endpoint(cgi, form), headers: json_headers)
          end
        end

        def perform_form(cgi, form)
          perform(
            method: :post,
            uri: endpoint(cgi),
            body: URI.encode_www_form(form),
            headers: post_headers,
          )
        end

        def perform(method:, uri:, body: nil, headers: {})
          env = { method: method, uri: uri, body: body, headers: headers }
          raw = @transport ? @transport.call(env) : http_request(env)
          normalize_result(raw)
        rescue Error
          raise
        rescue StandardError => e
          raise Error, scrub("Synology request failed: #{e.message}")
        end

        def http_request(env)
          uri = env[:uri]
          request = (env[:method] == :post ? Net::HTTP::Post : Net::HTTP::Get).new(uri)
          env[:headers].each { |key, value| request[key] = value if value.present? }
          request.body = env[:body] if env[:body]
          Net::HTTP.start(
            uri.host,
            uri.port,
            use_ssl: uri.scheme == "https",
            verify_mode: verify_ssl? ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE,
            verify_hostname: verify_ssl?,
            open_timeout: timeout,
            read_timeout: timeout,
            write_timeout: timeout,
          ) do |http|
            response = http.request(request)
            {
              status: response.code.to_i,
              body: response.body.to_s,
              headers: response.each_header.to_h,
            }
          end
        end

        def normalize_result(raw)
          return raw if raw.is_a?(Hash) && raw.key?(:status)

          {
            status: (raw[:status] || raw["status"]).to_i,
            body: (raw[:body] || raw["body"]).to_s,
            headers: raw[:headers] || raw["headers"] || {},
          }
        end

        def parse_result(raw, api, method)
          if (300..399).cover?(raw[:status])
            raise Error, redirect_message("#{api} #{method}", raw[:status])
          end

          data = json_body(raw[:body])
          unless data.is_a?(Hash)
            raise Error, scrub("#{api} #{method} returned HTTP #{raw[:status]}")
          end
          return unwrap(data) if data["success"] && raw[:status].between?(200, 299)

          code = integer_code(data.dig("error", "code"))
          message = error_message(data, api, method, raw[:status])
          raise SessionExpired.new(message, code: code) if SESSION_EXPIRED.include?(code)

          raise Error.new(message, code: code)
        end

        def unwrap(data)
          case data["data"]
          when Hash then data["data"]
          when Array then { "items" => data["data"] }
          when nil then {}
          else { "value" => data["data"] }
          end
        end

        def error_message(data, api, method, status)
          error = data["error"].is_a?(Hash) ? data["error"] : {}
          code = integer_code(error["code"])
          detail = ERROR_MESSAGES[code] || error["message"]
          extras = Array(error["errors"]).filter_map do |item|
            next unless item.is_a?(Hash)

            text = "code #{item["code"]}"
            text = "#{text} #{item["path"]}" if item["path"].present?
            text
          end
          message = "#{api} #{method} failed"
          message = "#{message} (#{code})" if code
          message = "#{message}: #{detail}" if detail.present?
          message = "#{message}. #{extras.join("; ")}" if extras.any?
          message = "#{message} (HTTP #{status})" if status && !status.between?(200, 299)
          scrub(message)
        end

        def login_failure(result)
          code = result&.dig(:code)
          detail = ERROR_MESSAGES[code]
          return "Synology login failed (#{code}): #{detail}" if detail

          "Synology login failed"
        end

        def redirect_message(what, status)
          "#{what} returned HTTP #{status}, a redirect. " \
            "eMCP does not follow it. Set SYNOLOGY_URL to the final https://host:5001 address."
        end

        def cgi_for(api)
          return @paths[api] if @paths.key?(api)

          @paths[api] = discover_path(api) || FALLBACK_PATHS[api] || "entry.cgi"
        end

        def discover_path(api)
          uri = endpoint("query.cgi", {
            "api" => "SYNO.API.Info",
            "version" => "1",
            "method" => "query",
            "query" => api,
          })
          raw = perform(method: :get, uri: uri, headers: json_headers)
          data = json_body(raw[:body])
          path = data.is_a?(Hash) ? data.dig("data", api, "path").to_s : ""
          path.presence
        rescue StandardError
          nil
        end

        def endpoint(cgi, params = nil)
          uri = URI.parse("#{base_url}/webapi/#{cgi}")
          encoded = encode_params(params || {})
          uri.query = URI.encode_www_form(encoded) if encoded.any?
          uri
        end

        def encode_params(params)
          params.to_h.each_with_object({}) do |(key, value), out|
            next if value.nil?

            encoded = encode_param(value)
            next if encoded.nil?

            out[key.to_s] = encoded
          end
        end

        def encode_param(value)
          case value
          when Hash, Array then JSON.generate(value)
          when TrueClass then "true"
          when FalseClass then "false"
          else value.to_s
          end
        end

        def json_body(raw)
          text = raw.to_s
          return {} if text.strip.empty?

          JSON.parse(text)
        rescue JSON::ParserError
          nil
        end

        def json_payload?(raw)
          type = header(raw, "content-type").to_s
          body = raw[:body].to_s.lstrip
          type.include?("json") || body.start_with?('{"success"', '{"error"')
        end

        def header(raw, name)
          headers = raw[:headers] || {}
          headers[name] || headers[name.to_s] || headers[name.capitalize] ||
            headers.find { |key, _| key.to_s.casecmp(name).zero? }&.last
        end

        def json_headers
          headers = { "Accept" => "application/json" }
          headers["X-SYNO-TOKEN"] = token if token.present?
          headers
        end

        def post_headers
          json_headers.merge("Content-Type" => "application/x-www-form-urlencoded; charset=utf-8")
        end

        def upload_headers(boundary)
          headers = { "Accept" => "application/json", "Content-Type" => "multipart/form-data; boundary=#{boundary}" }
          headers["X-SYNO-TOKEN"] = token if token.present?
          headers
        end

        def multipart_body(boundary, directory, filename, bytes, overwrite)
          safe_name = filename.to_s.gsub(/["\r\n]/, "")
          [
            "--#{boundary}",
            "Content-Disposition: form-data; name=\"path\"",
            "",
            directory.to_s,
            "--#{boundary}",
            "Content-Disposition: form-data; name=\"create_parents\"",
            "",
            "true",
            "--#{boundary}",
            "Content-Disposition: form-data; name=\"overwrite\"",
            "",
            overwrite ? "true" : "false",
            "--#{boundary}",
            %(Content-Disposition: form-data; name="file"; filename="#{safe_name}"),
            "Content-Type: application/octet-stream",
            "",
            bytes,
            "--#{boundary}--",
            "",
          ].join("\r\n")
        end

        def integer_code(value)
          return value if value.is_a?(Integer)
          return nil if value.nil? || value.to_s.strip.empty?

          Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def syno_name?(name)
          name.to_s.match?(/\ASYNO(?:\.[A-Za-z0-9_]+)+\z/)
        end

        def scrub(text)
          text.to_s.gsub(SECRET_QUERY) { "#{Regexp.last_match(1)}***" }
        end

        def sid
          @session&.dig(:sid).to_s
        end

        def token
          @session&.dig(:token).to_s
        end

        def username
          Emcp.sanitize_env_value(ENV["SYNOLOGY_USERNAME"])
        end

        def password
          Emcp.sanitize_env_value(ENV["SYNOLOGY_PASSWORD"])
        end

        def otp_code
          Emcp.sanitize_env_value(ENV["SYNOLOGY_OTP_CODE"])
        end

        def device_setting
          Emcp.sanitize_env_value(ENV["SYNOLOGY_DEVICE_ID"])
        end

        def verify_ssl?
          ActiveModel::Type::Boolean.new.cast(ENV.fetch("SYNOLOGY_VERIFY_SSL", "false"))
        end

        def timeout
          value = ENV.fetch("SYNOLOGY_TIMEOUT", "30").to_i
          value.positive? ? value : 30
        end

        def cache_key
          material = [ base_url, username, password, device_setting ].join("\0")
          "synology/session/#{Digest::SHA256.hexdigest(material)}"
        end

        def read_cache
          return unless @cache

          raw = @cache.read(cache_key)
          return unless raw.is_a?(Hash)
          return if raw["sid"].to_s.empty?

          {
            sid: raw["sid"].to_s,
            token: raw["synotoken"].to_s.presence,
            device_id: raw["device_id"].to_s.presence,
          }
        end

        def forget_cached_session
          return if @cache.nil? || username.empty? || Emcp.sanitize_env_value(ENV["SYNOLOGY_URL"]).empty?

          @cache.delete(cache_key)
        rescue StandardError
          nil
        end

        def write_cache
          return unless @cache && @session

          @cache.write(
            cache_key,
            {
              "sid" => @session[:sid],
              "synotoken" => @session[:token],
              "device_id" => @session[:device_id],
            },
            expires_in: SESSION_TTL,
          )
        end
      end
    end
  end
end

require_relative "files"
require_relative "downloads"
require_relative "system"

module Emcp
  module Servers
    module Synology
      class Client
        include Files
        include Downloads
        include System
      end
    end
  end
end

# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module Emcp
  module Servers
    module Voip
      class Client
        class Error < StandardError; end

        CALL_ID = /\Ac-[0-9a-f]{32}\z/
        OPEN_TIMEOUT = 3
        READ_TIMEOUT = 3

        def initialize(server)
          @server = server
        end

        def list_calls(active_only:, limit:)
          get("/calls", { "active" => active_only ? "1" : "0", "limit" => limit })
        end

        def call_status(call_id)
          id = call_id.to_s
          raise Error, "call_id non valido" unless id.match?(CALL_ID)

          get("/calls/#{id}")
        end

        private

        def get(path, query = nil)
          uri = bridge_uri(path, query)
          request = Net::HTTP::Get.new(uri)
          request["Accept"] = "application/json"
          request["X-Bridge-Token"] = @server.bridge_token
          perform(uri, request)
        end

        def bridge_uri(path, query)
          base = @server.bridge_url
          token = @server.bridge_token
          raise Error, "Bridge VoIP non configurato" if base.blank? || token.blank?

          uri = URI.join("#{base}/", path.delete_prefix("/"))
          raise Error, "URL del bridge non valido" unless uri.is_a?(URI::HTTPS) && uri.host.present?

          uri.query = URI.encode_www_form(query) if query.present?
          uri
        end

        def perform(uri, request)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = OPEN_TIMEOUT
          http.read_timeout = READ_TIMEOUT
          response = http.request(request)
          raise Error, "Il bridge VoIP ha risposto #{response.code}" unless response.is_a?(Net::HTTPSuccess)

          parsed = JSON.parse(response.body.to_s)
          raise Error, "Risposta del bridge non valida" unless parsed.is_a?(Hash)

          parsed
        rescue JSON::ParserError
          raise Error, "Risposta del bridge non valida"
        rescue Error
          raise
        rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, SystemCallError => error
          raise Error, "Bridge VoIP non raggiungibile (#{error.class})"
        end
      end
    end
  end
end

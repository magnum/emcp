# frozen_string_literal: true

require "json"
require "net/http"
require "securerandom"
require "uri"
require_relative "request_store"

module Emcp
  module Servers
    module Grokbot
      class Client
        class Error < StandardError; end

        READ_TOOLS = %w[list_bots list_chats read_chat search_chats].freeze
        WRITE_TOOLS = %w[send_message].freeze
        MAX_WAIT = 17
        DEFAULT_WAIT = 15
        MAX_TEXT = 4000
        READ_LIMIT = 30
        WRITE_LIMIT = 5

        def initialize(server)
          @server = server
        end

        def submit(tool, args)
          tool = tool.to_s
          raise Error, "Strumento sconosciuto: #{tool}" unless (READ_TOOLS + WRITE_TOOLS).include?(tool)

          args = args.to_h.transform_keys(&:to_s)
          enforce_policy!(tool, args)

          bucket = WRITE_TOOLS.include?(tool) ? "write" : "read"
          RequestStore.throttle!(@server.id, bucket, bucket == "write" ? WRITE_LIMIT : READ_LIMIT)

          request_id = SecureRandom.uuid
          RequestStore.create(@server.id, request_id, tool: tool)
          post_webhook(
            "requestId" => request_id,
            "tool" => tool,
            "args" => args,
            "replyUrl" => @server.callback_url,
            "sentAt" => Time.now.utc.iso8601,
            "ttlSeconds" => 300,
          )
          request_id
        end

        def await(request_id, wait_seconds = nil)
          seconds = (wait_seconds || DEFAULT_WAIT).to_i.clamp(1, MAX_WAIT)
          entry = RequestStore.wait(@server.id, request_id, seconds)
          raise Error, "Richiesta sconosciuta o scaduta: #{request_id}" if entry.nil?
          return pending(request_id, entry) if entry["status"] != "done"
          raise Error, format_error(entry["error"]) unless entry["ok"]

          entry["result"]
        end

        private

        def pending(request_id, entry)
          age = Time.now.utc - Time.iso8601(entry["created_at"])
          if age > 300
            raise Error, "Nessuna risposta da Grok Bot dopo #{age.to_i}s. Controlla la routine 'Richieste emcp grokbot'."
          end

          {
            "status" => "pending",
            "request_id" => request_id,
            "hint" => "Chiama grokbot_result con questo request_id tra qualche secondo."
          }
        end

        def format_error(error)
          return "Errore sconosciuto da Grok Bot" unless error.is_a?(Hash)

          "#{error["code"]}: #{error["message"]}"
        end

        def enforce_policy!(tool, args)
          bot = args["bot"].to_s.strip
          if WRITE_TOOLS.include?(tool)
            raise Error, "Scrittura disattivata per questa istanza (Allow write)" unless @server.allow_write?
            raise Error, "bot è obbligatorio" if bot.empty?
            raise Error, "Il bot '#{bot}' non è nella lista dei bot scrivibili" unless @server.writable_bot?(bot)

            text = args["text"].to_s.strip
            raise Error, "text è obbligatorio" if text.empty?
            raise Error, "text supera #{MAX_TEXT} caratteri" if text.length > MAX_TEXT

            args["text"] = text
          elsif bot.present? && @server.denied_bot?(bot)
            raise Error, "Il bot '#{bot}' è escluso dalla lettura"
          elsif tool == "search_chats" && bot.empty?
            args["exclude_bots"] = @server.read_denylist
          end
        end

        def post_webhook(envelope)
          uri = URI.parse(@server.webhook_url)
          raise Error, "URL del webhook non valido" unless uri.is_a?(URI::HTTPS) && uri.host.present?

          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = 5
          http.read_timeout = 10
          request = Net::HTTP::Post.new(uri)
          request["Content-Type"] = "application/json"
          request["Authorization"] = @server.webhook_authorization
          request.body = JSON.generate(envelope)
          response = http.request(request)
          raise Error, "Il webhook di Grok Bot ha risposto #{response.code}" unless response.is_a?(Net::HTTPSuccess)
        rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, SystemCallError => error
          raise Error, "Webhook di Grok Bot non raggiungibile (#{error.class})"
        end
      end
    end
  end
end

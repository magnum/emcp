# frozen_string_literal: true

module Emcp
  class ErrorReport
    MAX_TEXT = 20_000
    MAX_TRACE_LINES = 80

    attr_reader :exception, :request

    def initialize(request)
      @request = request
      @exception = request.env["action_dispatch.exception"]
    end

    def status
      return 500 unless exception

      ActionDispatch::ExceptionWrapper.new(request.env, exception).status_code
    end

    def title
      "#{exception_class}: #{summary}"
    end

    def exception_class
      exception&.class&.name || "Error"
    end

    def summary
      truncate(redact(utf8(exception&.message)))
    end

    def request_line
      method = request.env["action_dispatch.original_request_method"].presence || request.request_method
      path = request.env["action_dispatch.original_path"].presence || request.path
      "#{method} #{path}"
    end

    def request_id
      request.request_id
    end

    def service_output
      text = service_text
      text if text.present?
    end

    def stacktrace
      raw = Array(exception&.backtrace)
      cleaned = Rails.backtrace_cleaner.clean(raw)
      lines = cleaned.presence || raw
      header = "#{exception_class}: #{summary}"
      truncate(([ header ] + lines.first(MAX_TRACE_LINES)).map { |line| redact(utf8(line)) }.join("\n"))
    end

    def self.utf8(value)
      text = value.to_s.dup
      text = text.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub
    end

    private

    def service_text
      messages = cause_chain.map { |error| utf8(error.message) }
      match = messages.find { |message| external_output?(message) }
      truncate(redact(match)) if match
    end

    def cause_chain
      chain = []
      current = exception
      while current && chain.size < 6
        chain << current
        current = current.cause
      end
      chain
    end

    def external_output?(message)
      message.include?("<!DOCTYPE") ||
        message.include?("<html") ||
        message.match?(/\bAPI\s+\d{3}:/) ||
        message.match?(/\bexited\s+\d+:/)
    end

    def utf8(value) = self.class.utf8(value)

    def redact(text)
      text.to_s
        .gsub(/(?i)(authorization:\s*bearer\s+)\S+/, '\1[redacted]')
        .gsub(/(?i)((?:access_token|refresh_token|client_secret|password|api_key|token)["']?\s*[:=]\s*["']?)[^\s"'&]+/, '\1[redacted]')
    end

    def truncate(text)
      value = text.to_s
      return value if value.length <= MAX_TEXT

      "#{value[0, MAX_TEXT]}\n...[truncated]"
    end
  end
end

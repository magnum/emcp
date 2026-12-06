# frozen_string_literal: true

require "openssl"

module Emcp
  module Servers
    module Voip
      # HMAC-SHA256 over "timestamp.body", as sent in X-Voip-Signature.
      module Signature
        module_function

        def header(token, timestamp, body)
          "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", token.to_s, "#{timestamp}.#{body}")}"
        end

        def match?(token, timestamp, body, presented)
          return false if token.blank? || presented.blank?

          Emcp.secure_equals(header(token, timestamp, body), presented.to_s.strip)
        end
      end
    end
  end
end

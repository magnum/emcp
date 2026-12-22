# frozen_string_literal: true

require "openssl"

module Emcp
  module Servers
    module Slack
      class RequestSignature
        MAX_AGE = 5 * 60

        def self.valid?(secret:, body:, timestamp:, signature:, now: Time.now)
          presented = signature.to_s
          stamped = timestamp.to_s
          if secret.to_s.empty? || stamped.empty? || presented.empty?
            false
          elsif (now.to_i - stamped.to_i).abs > MAX_AGE
            false
          else
            expected = "v0=#{OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, "v0:#{stamped}:#{body}")}"
            expected.bytesize == presented.bytesize &&
              ActiveSupport::SecurityUtils.secure_compare(expected, presented)
          end
        end
      end
    end
  end
end

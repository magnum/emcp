# frozen_string_literal: true

module McpServers
  module Voip
    class CallbacksController < ApplicationController
      skip_forgery_protection

      MAX_BYTES = 1.megabyte

      def create
        server = McpServer.find_by(id: params[:id])
        head :not_found and return unless server.is_a?(Emcp::Servers::Voip::Server)

        presented = request.authorization.to_s.delete_prefix("Bearer ").strip
        head :unauthorized and return unless server.callback_token_match?(presented)

        raw = request.raw_post
        head :content_too_large and return if raw.bytesize > MAX_BYTES

        if server.accept_callback!(raw)
          head :accepted
        else
          head :unprocessable_entity
        end
      end
    end
  end
end

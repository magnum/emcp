# frozen_string_literal: true

module McpServers
  module Voip
    class EventsController < ApplicationController
      skip_forgery_protection

      def create
        server = McpServer.find_by(id: params[:id])
        head :not_found and return unless server.is_a?(Emcp::Servers::Voip::Server)

        raw = request.raw_post
        head :content_too_large and return if raw.bytesize > Emcp::Servers::Voip::Server::MAX_EVENT_BYTES

        case server.accept_event!(
          raw,
          token: request.headers["X-Bridge-Token"],
          timestamp: request.headers["X-Voip-Timestamp"],
          signature: request.headers["X-Voip-Signature"],
        )
        when :accepted
          head :accepted
        when :unauthorized
          head :unauthorized
        else
          head :unprocessable_entity
        end
      end
    end
  end
end

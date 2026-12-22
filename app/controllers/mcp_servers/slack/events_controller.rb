# frozen_string_literal: true

module McpServers
  module Slack
    class EventsController < ApplicationController
      skip_forgery_protection

      def create
        server = McpServer.find_by(id: params[:id])
        if server.is_a?(Emcp::Servers::Slack::Server)
          raw = request.raw_post
          if server.slack_signature_valid?(
            body: raw,
            timestamp: request.headers["X-Slack-Request-Timestamp"],
            signature: request.headers["X-Slack-Signature"],
          )
            accept(server, raw)
          else
            head :unauthorized
          end
        else
          head :not_found
        end
      end

      private

      def accept(server, raw)
        payload = JSON.parse(raw)
        if payload["type"] == "url_verification"
          render json: { challenge: payload["challenge"].to_s }
        else
          server.accept_slack_event!(payload)
          head :ok
        end
      rescue JSON::ParserError
        head :bad_request
      end
    end
  end
end

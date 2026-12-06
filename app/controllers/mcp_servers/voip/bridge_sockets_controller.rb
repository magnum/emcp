# frozen_string_literal: true

module McpServers
  module Voip
    class BridgeSocketsController < ApplicationController
      skip_forgery_protection

      def show
        return head :not_found unless params[:type_code] == "voip"

        server = ::McpServer.find_by(id: params[:id])
        return head :not_found unless server.is_a?(Emcp::Servers::Voip::Server)
        return head :unauthorized unless server.bridge_token_match?(presented_token(server))
        return head :upgrade_required unless websocket?
        return head :internal_server_error unless request.env["rack.hijack"]

        request.env["rack.hijack"].call
        Emcp::Servers::Voip::BridgeConnection.open(io: request.env["rack.hijack_io"], env: request.env, server: server)
        head :switching_protocols
      end

      private

      def presented_token(server)
        bearer = request.authorization.to_s.sub(/\ABearer\s+/i, "").strip
        return bearer if bearer.present?

        request.get_header("HTTP_SEC_WEBSOCKET_PROTOCOL").to_s.split(/\s*,\s*/).each do |item|
          next unless item.start_with?("emcp-voip.")

          candidate = item.delete_prefix("emcp-voip.")
          return candidate if server.bridge_token_match?(candidate)
        end
        ""
      end

      def websocket?
        upgrade = request.get_header("HTTP_UPGRADE").to_s
        connection = request.get_header("HTTP_CONNECTION").to_s
        upgrade.casecmp("websocket").zero? && connection.downcase.split(/\s*,\s*/).include?("upgrade")
      end
    end
  end
end

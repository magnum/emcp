# frozen_string_literal: true

module HostMcp
  class ToolsController < ApplicationController
    skip_before_action :verify_authenticity_token, only: :create
    before_action :authorize_host_mcp!, only: :create
    before_action :require_authentication, only: :index

    def index
      render json: {
        server_id: host_mcp.activity_log_code,
        tools: host_mcp.tool_catalog,
      }
    end

    def create
      result = host_mcp.call_tool(params[:tool], tool_params.to_h)
      text = result.respond_to?(:content) ? result.content.first[:text] : result.to_s
      render json: { result: text }
    rescue KeyError, SecurityError, StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    private

    def authorize_host_mcp!
      payload = HostOauthProvider.new.load_access_token(bearer_token)
      unless payload
        headers["WWW-Authenticate"] =
          %(Bearer error="invalid_token", resource_metadata="#{Emcp::HostMcp.new(nil).oauth_protected_resource_metadata_url}")
        render json: { error: "invalid_token", error_description: "Authentication required" }, status: :unauthorized
        return
      end

      Current.remote_ip = request.remote_ip
      Current.user = payload[:user]
      Current.mcp_actor = Current.user&.email.presence || payload[:client_name].presence || "-"
    end

    def host_mcp
      user = Current.user || current_user
      @host_mcp ||= Emcp::HostMcp.new(user)
    end

    def bearer_token
      pattern = /^Bearer /i
      header = request.authorization.to_s
      return header.sub(pattern, "") if header.match?(pattern)

      params[:token].presence
    end

    def tool_params
      params.except(:controller, :action, :tool, :format, :token).permit!
    end
  end
end

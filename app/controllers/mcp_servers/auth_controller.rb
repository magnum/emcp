# frozen_string_literal: true

module McpServers
  class AuthController < ApplicationController
    include McpAuthenticatable

    before_action :require_authentication
    before_action :load_server

    def show
      @state = params[:state]
      if @state.present? && !oauth_provider.valid_state?(@state)
        redirect_to mcp_server_path(@server), alert: "Invalid OAuth state"
      end
    end

    def status
      @status = @server.auth_status(force: params[:refresh].present?)

      respond_to do |format|
        format.html do
          render partial: "mcp_servers/auth_status_badge",
                 locals: { server: @server, status: @status }
        end
        format.json do
          render json: @status.merge(
            server_id: @server.activity_log_code,
            refreshed: params[:refresh].present?,
          )
        end
      end
    end

    def credentials
      @server.apply_credentials(params.to_unsafe_h)
      redirect_to auth_mcp_server_path(@server), notice: "Credentials saved"
    rescue StandardError => e
      redirect_to auth_mcp_server_path(@server), alert: e.message
    end

    def continue
      state = params[:state].to_s
      redirect_to oauth_provider.authorize_login(state: state), allow_other_host: true
    rescue McpOauthProvider::OAuthError => e
      redirect_to auth_mcp_server_path(@server), alert: e.message
    end

    def logout
      count = oauth_provider.revoke_all!
      @server.clear_credentials! if params[:clear_integration].present?
      redirect_to auth_mcp_server_path(@server), notice: "Revoked #{count} MCP tokens"
    end

    def clear_service
      @server.clear_credentials!
      redirect_to auth_mcp_server_path(@server),
                  notice: "Service credentials cleared — authenticate again below " \
                          "(Save credentials or Retrieve OAuth token)."
    rescue StandardError => e
      redirect_to auth_mcp_server_path(@server), alert: e.message
    end

    def refresh_tools
      unless @server.respond_to?(:refresh_tools!)
        return redirect_to auth_mcp_server_path(@server), alert: "Refresh tools is not available for this integration"
      end

      result = @server.refresh_tools!
      count = result.is_a?(Hash) ? result[:tools] || result["tools"] : nil
      notice = count.nil? ? "Tools refreshed" : "Tools refreshed (#{count})"
      redirect_to auth_mcp_server_path(@server), notice: notice
    rescue StandardError => e
      redirect_to auth_mcp_server_path(@server), alert: e.message
    end

    private

    def load_server
      @server = mcp_server
    end
  end
end

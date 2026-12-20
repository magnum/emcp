# frozen_string_literal: true

module HostMcp
  class AuthController < ApplicationController
    before_action :require_authentication

    def show
      @state = params[:state].to_s
      if @state.present? && !provider.valid_state?(@state)
        redirect_to mcp_servers_path, alert: "Invalid OAuth state"
      end
    end

    def continue
      state = params[:state].to_s
      redirect_to provider.authorize_login(state: state, user: current_user), allow_other_host: true
    rescue McpOauthProvider::OAuthError => e
      redirect_to host_mcp_auth_path(state: state), alert: e.message
    end

    private

    def provider
      @provider ||= HostOauthProvider.new
    end
  end
end

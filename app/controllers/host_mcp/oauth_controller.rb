# frozen_string_literal: true

module HostMcp
  class OauthController < ApplicationController
    include McpCors

    skip_before_action :verify_authenticity_token, raise: false

    def protected_resource
      render json: provider.protected_resource_metadata
    end

    def authorization_server
      render json: provider.authorization_server_metadata
    end

    def authorize
      url = provider.start_authorization(params.to_unsafe_h)
      redirect_to url, allow_other_host: true
    rescue McpOauthProvider::OAuthError => e
      render json: e.payload, status: e.status
    end

    def register
      render json: provider.register_client(params.to_unsafe_h), status: :created
    rescue McpOauthProvider::OAuthError => e
      render json: e.payload, status: e.status
    end

    def token
      render json: provider.token_request(params.to_unsafe_h)
    rescue McpOauthProvider::OAuthError => e
      render json: e.payload, status: e.status
    end

    def revoke
      provider.revoke_token(params[:token].to_s)
      head :ok
    end

    private

    def provider
      @provider ||= HostOauthProvider.new
    end
  end
end

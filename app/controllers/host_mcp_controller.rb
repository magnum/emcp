# frozen_string_literal: true

class HostMcpController < ApplicationController
  include McpCors

  skip_before_action :verify_authenticity_token, raise: false
  before_action :authorize_host_mcp!, except: :options

  def create
    body = request.body.read
    if body.blank?
      return render json: { error: "empty request body" }, status: :bad_request
    end

    result = host_mcp.handle_mcp_json(body)
    if result.nil?
      head :accepted
    elsif result.is_a?(String)
      render plain: result, content_type: "application/json"
    else
      render json: result
    end
  end

  def method_not_allowed
    response.set_header("Allow", "POST, OPTIONS")
    head :method_not_allowed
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
    Current.mcp_actor =
      if Current.user
        Current.user.email
      elsif payload[:client_name].present?
        "oauth:#{payload[:client_name]}"
      elsif payload[:client_id].present?
        "oauth:#{payload[:client_id]}"
      else
        payload[:subject].presence || "-"
      end
  end

  def host_mcp
    @host_mcp ||= Emcp::HostMcp.new(Current.user)
  end

  def bearer_token
    pattern = /^Bearer /i
    header = request.authorization.to_s
    return header.sub(pattern, "") if header.match?(pattern)

    params[:token].presence
  end
end

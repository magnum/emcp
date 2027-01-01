# frozen_string_literal: true

module Emcp
  class ExceptionsApp
    PUBLIC = ActionDispatch::PublicExceptions.new(Rails.public_path)

    def self.call(env)
      new.call(env)
    end

    def call(env)
      return PUBLIC.call(env) unless detailed_page?(env)

      ErrorsController.action(:show).call(env)
    rescue StandardError
      PUBLIC.call(env)
    end

    private

    def detailed_page?(env)
      exception = env["action_dispatch.exception"]
      return false unless exception

      status = ActionDispatch::ExceptionWrapper.new(env, exception).status_code
      status >= 500 && html_request?(env) && signed_in?(env)
    end

    def html_request?(env)
      path = env["action_dispatch.original_path"].to_s
      return false if path.end_with?("/mcp") || path.include?("/mcp/")

      accept = env["HTTP_ACCEPT"].to_s
      accept.blank? || accept.include?("text/html") || accept.include?("*/*")
    end

    def signed_in?(env)
      user_id = ActionDispatch::Request.new(env).session[:user_id]
      user_id.present? && User.exists?(id: user_id)
    rescue StandardError
      false
    end
  end
end

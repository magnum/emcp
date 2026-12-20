# frozen_string_literal: true

# Proactive refresh of *provider* credentials (Google, Fatture, Twitter, Bluesky, …).
# Distinct from EmcpAuthTokenRefreshJob, which only extends EmCP-issued MCP client OAuth TTLs.
module McpServer::ServiceTokenRefresh
  extend ActiveSupport::Concern

  class_methods do
    def default_service_token_refresh_in_minutes
      nil
    end
  end

  def service_token_refresh_enabled?
    service_token_refresh_in_minutes.to_i.positive?
  end

  def schedule_service_token_refresh_job!(except_job_id: nil)
    return unless service_token_refresh_enabled?
    return if ServerAuthTokenRefreshJob.pending_for?(self, except_job_id: except_job_id)

    ServerAuthTokenRefreshJob.enqueue_safely(self, wait: service_token_refresh_in_minutes.minutes)
  end

  # Override in integrations that can renew provider tokens without operator re-auth.
  # Public: ServerAuthTokenRefreshJob calls this. Return true when credentials were updated.
  def refresh_service_token!
    false
  end
end

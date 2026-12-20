# frozen_string_literal: true

# Drops finished ServerAuthTokenRefreshJob rows older than 24 hours.
class ClearRefreshJobLogsJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: -> { "clear_refresh_job_logs" }, duration: 1.hour

  def perform
    deleted = ServerAuthTokenRefreshJob.clear_finished_logs!
    Rails.logger.info("[refresh jobs] deleted #{deleted} finished rows older than 24h")
  end
end

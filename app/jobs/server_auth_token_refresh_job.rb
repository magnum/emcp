# frozen_string_literal: true

# Refreshes external provider tokens (Google, Fatture in Cloud, Twitter, Bluesky, …)
# on a schedule driven by mcp_servers.service_token_refresh_in_minutes.
class ServerAuthTokenRefreshJob < ApplicationJob
  queue_as :default
  discard_on ActiveJob::DeserializationError

  FINISHED_LOG_RETENTION = 24.hours

  def perform(mcp_server)
    return unless mcp_server.service_token_refresh_enabled?

    mcp_server.load_credentials!
    ok = mcp_server.refresh_service_token!
    Rails.logger.info("[#{mcp_server.activity_log_code}] service token refresh #{ok ? "updated" : "skipped_or_failed"}")
  ensure
    if mcp_server&.service_token_refresh_enabled?
      mcp_server.schedule_service_token_refresh_job!(except_job_id: job_id)
    end
  end

  def self.pending_for?(server, except_job_id: nil)
    if queue_adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter)
      queue_adapter.enqueued_jobs.any? do |job|
        next false unless job[:job] == self
        next false if except_job_id.present? && job[:job_id] == except_job_id

        argument_server_id(job[:args]) == server.id
      end
    elsif defined?(SolidQueue::Job)
      pending_scope(except_job_id: except_job_id).where("arguments LIKE ?", "%#{sanitized_gid(server)}%").exists?
    else
      false
    end
  end

  def self.clear_finished_logs!
    return 0 unless defined?(SolidQueue::Job)

    deleted = 0
    SolidQueue::Job.clearable(finished_before: FINISHED_LOG_RETENTION.ago, class_name: name).in_batches(of: 1_000) do |batch|
      deleted += batch.delete_all
    end
    deleted
  end

  def self.argument_server_id(arguments)
    value = Array(arguments).first
    return value.id if value.is_a?(McpServer)

    gid = value.is_a?(Hash) ? (value["_aj_globalid"] || value[:_aj_globalid]) : value
    GlobalID.parse(gid.to_s)&.model_id&.to_i
  end

  def self.pending_scope(except_job_id: nil)
    # A failed row stays unfinished. Counting it as pending would freeze the chain.
    scope = SolidQueue::Job.where(class_name: name, finished_at: nil).where.missing(:failed_execution)
    scope = scope.where.not(active_job_id: except_job_id) if except_job_id.present?
    scope
  end
  private_class_method :pending_scope

  def self.sanitized_gid(server)
    SolidQueue::Job.sanitize_sql_like(server.to_gid.to_s)
  end
  private_class_method :sanitized_gid
end

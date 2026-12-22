# frozen_string_literal: true

class SlackMentionJob < ApplicationJob
  queue_as :default

  def perform(server_id, payload)
    server = McpServer.find_by(id: server_id)
    if server.is_a?(Emcp::Servers::Slack::Server)
      server.deliver_app_mention!(payload)
    end
  end
end

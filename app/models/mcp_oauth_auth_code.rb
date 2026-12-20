# frozen_string_literal: true

class McpOauthAuthCode < ApplicationRecord
  belongs_to :mcp_server, optional: true
  belongs_to :user, optional: true
  belongs_to :mcp_oauth_client

  validates :code, presence: true, uniqueness: true

  def active?
    expires_at.future?
  end
end

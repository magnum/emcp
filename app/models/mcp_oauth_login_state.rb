# frozen_string_literal: true

class McpOauthLoginState < ApplicationRecord
  belongs_to :mcp_server, optional: true
  belongs_to :user, optional: true

  validates :state, presence: true, uniqueness: true

  def active?
    expires_at.future?
  end
end

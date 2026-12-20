# frozen_string_literal: true

class AllowHostMcpOauth < ActiveRecord::Migration[8.1]
  def change
    change_column_null :mcp_oauth_clients, :mcp_server_id, true
    change_column_null :mcp_oauth_access_tokens, :mcp_server_id, true
    change_column_null :mcp_oauth_refresh_tokens, :mcp_server_id, true
    change_column_null :mcp_oauth_auth_codes, :mcp_server_id, true
    change_column_null :mcp_oauth_login_states, :mcp_server_id, true

    add_reference :mcp_oauth_access_tokens, :user, foreign_key: true
    add_reference :mcp_oauth_refresh_tokens, :user, foreign_key: true
    add_reference :mcp_oauth_auth_codes, :user, foreign_key: true
    add_reference :mcp_oauth_login_states, :user, foreign_key: true
  end
end

# frozen_string_literal: true

class RemoveGrokbotServers < ActiveRecord::Migration[8.1]
  SERVER_TYPE = "Emcp::Servers::Grokbot::Server"
  TYPE_CODE = "grokbot"

  CHILD_TABLES = %w[
    mcp_oauth_access_tokens
    mcp_oauth_auth_codes
    mcp_oauth_refresh_tokens
    mcp_oauth_login_states
    mcp_provider_oauth_states
    mcp_oauth_clients
    basecamp_projects
  ].freeze

  HOOKS = {
    "whatsapp_hooks" => [ "whatsapp_hook_receipts", "whatsapp_hook_id" ],
    "telegram_hooks" => [ "telegram_hook_receipts", "telegram_hook_id" ],
    "basecamp_hooks" => [ "basecamp_hook_receipts", "basecamp_hook_id" ]
  }.freeze

  def up
    purge_cache_entries
    return unless table_exists?(:mcp_servers) && table_exists?(:mcp_server_types)

    say_with_time "remove grokbot server instances" do
      ids = grokbot_server_ids
      delete_instances(ids) if ids.any?
      execute "DELETE FROM mcp_server_types WHERE code = #{quote(TYPE_CODE)}"
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private

  def grokbot_server_ids
    select_values(<<~SQL.squish).map { |id| Integer(id) }
      SELECT id FROM mcp_servers
      WHERE type = #{quote(SERVER_TYPE)}
         OR mcp_server_type_id IN (
           SELECT id FROM mcp_server_types WHERE code = #{quote(TYPE_CODE)}
         )
    SQL
  end

  def delete_instances(ids)
    list = ids.join(",")
    delete_hooks(list)
    CHILD_TABLES.each do |table|
      delete_from(table, "mcp_server_id IN (#{list})")
    end
    delete_from("context_memberships", "mcp_server_id IN (#{list}) OR context_id IN (#{list})")
    delete_from("taggings", "taggable_type = #{quote("McpServer")} AND taggable_id IN (#{list})")
    execute "DELETE FROM mcp_servers WHERE id IN (#{list})"
  end

  def delete_hooks(list)
    HOOKS.each do |hooks, (receipts, foreign_key)|
      next unless table_exists?(hooks)

      if table_exists?(receipts)
        execute <<~SQL.squish
          DELETE FROM #{quote_table_name(receipts)}
          WHERE #{quote_column_name(foreign_key)} IN (
            SELECT id FROM #{quote_table_name(hooks)}
            WHERE mcp_server_id IN (#{list})
          )
        SQL
      end
      delete_from(hooks, "mcp_server_id IN (#{list})")
    end
  end

  def delete_from(table, condition)
    return unless table_exists?(table)

    execute "DELETE FROM #{quote_table_name(table)} WHERE #{condition}"
  end

  def purge_cache_entries
    return unless defined?(SolidCache::Record)

    SolidCache::Record.each_shard do
      cache = SolidCache::Entry.connection
      next unless cache.data_source_exists?(SolidCache::Entry.table_name)

      SolidCache::Entry.where(cache_key_predicate(cache), *cache_key_binds(cache)).delete_all
    end
  rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished
    nil
  end

  def cache_key_predicate(cache)
    key = cache.quote_column_name("key")
    if cache.adapter_name.match?(/sqlite/i)
      "instr(CAST(#{key} AS TEXT), ?) > 0 OR instr(CAST(#{key} AS TEXT), ?) > 0"
    else
      "CAST(#{key} AS TEXT) LIKE ? OR CAST(#{key} AS TEXT) LIKE ?"
    end
  end

  def cache_key_binds(cache)
    if cache.adapter_name.match?(/sqlite/i)
      [ "grokbot/req/", "grokbot/rate/" ]
    else
      [ "%grokbot/req/%", "%grokbot/rate/%" ]
    end
  end
end

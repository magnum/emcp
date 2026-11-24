# frozen_string_literal: true

class RenameJethrServerToJethrCustom < ActiveRecord::Migration[8.1]
  def up
    return unless table_exists?(:mcp_server_types)

    say_with_time "rename jethr server type to jethr-custom" do
      execute <<~SQL.squish
        UPDATE mcp_servers
        SET name = 'jethr-custom'
        WHERE name = 'Jethr'
          AND mcp_server_type_id IN (
            SELECT id FROM mcp_server_types WHERE code = 'jethr'
          )
      SQL

      if select_value("SELECT id FROM mcp_server_types WHERE code = 'jethr-custom'")
        execute <<~SQL.squish
          UPDATE mcp_servers
          SET mcp_server_type_id = (
            SELECT id FROM mcp_server_types WHERE code = 'jethr-custom'
          )
          WHERE mcp_server_type_id IN (
            SELECT id FROM mcp_server_types WHERE code = 'jethr'
          )
        SQL
        execute "DELETE FROM mcp_server_types WHERE code = 'jethr'"
      else
        execute <<~SQL.squish
          UPDATE mcp_server_types
          SET code = 'jethr-custom', name = 'jethr-custom'
          WHERE code = 'jethr'
        SQL
      end
    end
  end

  def down
    return unless table_exists?(:mcp_server_types)

    execute <<~SQL.squish
      UPDATE mcp_servers
      SET name = 'Jethr'
      WHERE name = 'jethr-custom'
        AND mcp_server_type_id IN (
          SELECT id FROM mcp_server_types WHERE code = 'jethr-custom'
        )
    SQL
    execute <<~SQL.squish
      UPDATE mcp_server_types
      SET code = 'jethr', name = 'Jethr'
      WHERE code = 'jethr-custom'
    SQL
  end
end

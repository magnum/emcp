# frozen_string_literal: true

class CreateSlackHooks < ActiveRecord::Migration[8.1]
  def change
    create_table :slack_hooks do |t|
      t.references :mcp_server, null: false, foreign_key: true
      t.string :url, null: false
      t.text :secret, null: false
      t.string :secret_header, null: false, default: "Authorization"
      t.boolean :enabled, null: false, default: false
      t.string :channel_ids, null: false, default: ""
      t.string :channel_types, null: false, default: "channel,group"
      t.string :respond_when, null: false, default: "mention"
      t.string :consider_words, null: false, default: "bot"
      t.timestamps
    end

    create_table :slack_hook_receipts do |t|
      t.references :slack_hook, null: false, foreign_key: true
      t.string :message_id, null: false
      t.string :outcome, null: false
      t.string :reason
      t.references :webhook, foreign_key: { on_delete: :nullify }
      t.timestamps
    end

    add_index :slack_hook_receipts, [ :slack_hook_id, :message_id ], unique: true,
              name: "index_slack_hook_receipts_on_hook_and_message"
    add_check_constraint :slack_hook_receipts, "outcome IN ('sent', 'filtered')", name: "slack_hook_receipts_outcome"
  end
end

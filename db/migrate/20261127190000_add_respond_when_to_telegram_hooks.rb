# frozen_string_literal: true

class AddRespondWhenToTelegramHooks < ActiveRecord::Migration[8.1]
  def change
    change_table :telegram_hooks, bulk: true do |t|
      t.string :respond_when, null: false, default: "always"
      t.string :consider_words, null: false, default: "bot"
    end
  end
end
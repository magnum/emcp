# frozen_string_literal: true

class AddNotAuthDetectedAtToContextMemberships < ActiveRecord::Migration[8.1]
  def change
    add_column :context_memberships, :not_auth_detected_at, :datetime
  end
end

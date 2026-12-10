class CreateAgentNotificationPreferences < ActiveRecord::Migration[8.2]
  def change
    create_table :agent_notification_preferences do |t|
      t.references :membership, null: false, index: false, foreign_key: { to_table: :workspace_memberships, on_delete: :cascade }
      t.references :agent, null: false, foreign_key: { on_delete: :cascade }
      t.boolean :enabled, null: false
      t.timestamps
      t.index %i[ membership_id agent_id ], unique: true
    end
  end
end

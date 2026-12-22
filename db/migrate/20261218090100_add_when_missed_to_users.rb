# If I miss something (Settings, Notifications): after a notice goes unseen, a card stays in the app, or goes on by
# text or by email. Each person keeps what they had: an owner of any agent whose cards went
# by text is on text, everyone else on email. agents.texts_approvals stays, no longer read, for a later release to drop.
class AddWhenMissedToUsers < ActiveRecord::Migration[8.2]
  def up
    add_column :users, :when_missed, :string, default: "email", null: false
    add_check_constraint :users, "when_missed IN ('app', 'text', 'email')", name: "user_when_missed"
    execute <<~SQL
      UPDATE users SET when_missed = 'text' WHERE id IN (
        SELECT workspace_memberships.user_id FROM workspace_memberships
        JOIN agents ON agents.workspace_id = workspace_memberships.workspace_id
        WHERE workspace_memberships.role = 'owner' AND agents.texts_approvals = #{connection.quoted_true})
    SQL
  end

  def down
    remove_check_constraint :users, name: "user_when_missed"
    remove_column :users, :when_missed
  end
end

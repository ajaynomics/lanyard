class AddTrialToUsers < ActiveRecord::Migration[8.2]
  def change
    # Until when a self-serve person's agents may think on the install's Claude (User#on_trial?).
    add_column :users, :trial_ends_at, :datetime
    # When the one reminder that it ends tomorrow went (User#remind_of_trial_end).
    add_column :users, :trial_reminded_at, :datetime

    # Everyone already signed up self-serve starts theirs now, as if they signed up at the deploy.
    up_only do
      ends = DurableAssistants.config(:app, :trial_days, default: 2).days.from_now # the setting is gone; 2 was its default
      execute <<~SQL
        UPDATE users SET trial_ends_at = #{connection.quote(ends)} WHERE id IN (
          SELECT workspace_memberships.user_id FROM workspace_memberships
          JOIN workspaces ON workspaces.id = workspace_memberships.workspace_id
          WHERE workspace_memberships.role = 'owner' AND workspaces.personal = TRUE AND workspaces.self_serve = TRUE)
      SQL
    end
  end
end

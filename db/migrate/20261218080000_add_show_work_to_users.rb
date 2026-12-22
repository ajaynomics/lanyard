class AddShowWorkToUsers < ActiveRecord::Migration[8.2]
  def change
    # Show assistant work (Settings › You): a reply's thinking, each done step in full and the status line's
    # Details. Off for anyone new; the thread hides them for that person alone ([data-show-work]).
    add_column :users, :show_work, :boolean, default: false, null: false

    # Everyone already here sees them as before, unless their own workspace is self-serve.
    up_only do
      execute <<~SQL
        UPDATE users SET show_work = TRUE WHERE id NOT IN (
          SELECT workspace_memberships.user_id FROM workspace_memberships
          JOIN workspaces ON workspaces.id = workspace_memberships.workspace_id
          WHERE workspace_memberships.role = 'owner' AND workspaces.personal = TRUE AND workspaces.self_serve = TRUE)
      SQL
    end
  end
end

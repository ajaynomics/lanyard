class ReplaceConcourseSyncedAtWithNamedAt < ActiveRecord::Migration[8.2]
  def up
    add_column :workspaces, :concourse_home_named_at, :datetime
    # A home the install named carries synced_at; any other was named by a person.
    execute "UPDATE workspaces SET concourse_home_named_at = CURRENT_TIMESTAMP WHERE concourse_home IS NOT NULL AND concourse_synced_at IS NULL"
    remove_column :workspaces, :concourse_synced_at
  end

  def down
    add_column :workspaces, :concourse_synced_at, :datetime
    execute "UPDATE workspaces SET concourse_synced_at = CURRENT_TIMESTAMP WHERE concourse_home IS NOT NULL AND concourse_home_named_at IS NULL"
    remove_column :workspaces, :concourse_home_named_at
  end
end

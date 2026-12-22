class AddConcourseSyncedAtToWorkspaces < ActiveRecord::Migration[8.2]
  def change
    add_column :workspaces, :concourse_synced_at, :datetime
  end
end

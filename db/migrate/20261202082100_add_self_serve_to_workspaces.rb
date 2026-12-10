class AddSelfServeToWorkspaces < ActiveRecord::Migration[8.2]
  def change
    add_column :workspaces, :self_serve, :boolean, default: false, null: false
  end
end

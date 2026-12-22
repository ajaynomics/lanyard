class AddPageRefusalsToWorkspaces < ActiveRecord::Migration[8.2]
  def change
    add_column :workspaces, :page_refusals, :text, null: false, default: ""
  end
end

class AddDeliveryToAgentsWorkspacesAndUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :delivery, :string
    add_column :workspaces, :delivery, :string
    add_column :users, :delivery, :string
  end
end

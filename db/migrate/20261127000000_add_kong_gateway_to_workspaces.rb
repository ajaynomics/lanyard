class AddKongGatewayToWorkspaces < ActiveRecord::Migration[8.2]
  def change
    add_column :workspaces, :kong_base_url, :string
    add_column :workspaces, :kong_virtual_key, :text
  end
end

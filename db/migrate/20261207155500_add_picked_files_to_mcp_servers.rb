class AddPickedFilesToMcpServers < ActiveRecord::Migration[8.2]
  def change
    add_column :mcp_servers, :picked_files, :json, default: [], null: false
  end
end

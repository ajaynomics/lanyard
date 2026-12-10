class AddSshBrowserRelayToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :ssh_browser_relay_user, :string
    add_column :computers, :ssh_browser_relay_host, :string
    add_column :computers, :ssh_browser_relay_port, :integer
  end
end

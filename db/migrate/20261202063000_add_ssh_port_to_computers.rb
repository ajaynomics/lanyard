class AddSshPortToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :ssh_port, :integer
  end
end

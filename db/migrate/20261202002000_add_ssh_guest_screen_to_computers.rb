class AddSshGuestScreenToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :ssh_guest_screen, :boolean, default: false, null: false
    add_column :computers, :ssh_screen_display, :string
    add_column :computers, :ssh_screen_port, :integer
  end
end

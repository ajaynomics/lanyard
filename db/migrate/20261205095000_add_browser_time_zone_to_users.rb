class AddBrowserTimeZoneToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :browser_time_zone, :string
  end
end

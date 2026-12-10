class AddKeepImageToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :keep_image, :boolean, default: false, null: false
  end
end

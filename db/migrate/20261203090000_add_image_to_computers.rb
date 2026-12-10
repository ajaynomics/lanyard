class AddImageToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :image, :string
    add_column :computers, :image_told_at, :datetime
  end
end

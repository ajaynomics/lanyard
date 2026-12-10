class AddSpriteImageToConversations < ActiveRecord::Migration[8.2]
  def change
    add_column :conversations, :sprite_image, :string
  end
end

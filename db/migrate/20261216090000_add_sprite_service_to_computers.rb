# A Sprite computer may name its own Sprites service, which deploy configures
# for the sidecar (SPRITES_<NAME>_URL, SPRITES_<NAME>_TOKEN). Only the name is
# kept: never a URL or a token. Null is the install's own, as before.
class AddSpriteServiceToComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :computers, :sprite_service, :string
  end
end

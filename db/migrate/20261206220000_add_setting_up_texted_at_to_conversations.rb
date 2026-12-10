class AddSettingUpTextedAtToConversations < ActiveRecord::Migration[8.2]
  def change
    add_column :conversations, :setting_up_texted_at, :datetime
  end
end

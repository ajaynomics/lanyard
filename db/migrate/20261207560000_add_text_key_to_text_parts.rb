# The parts of one text share a key, so a part that fails stops the parts
# after it, with or without a dispatch (TextPart). Parts kept before it have
# none and go as they did.
class AddTextKeyToTextParts < ActiveRecord::Migration[8.2]
  def change
    add_column :text_parts, :text_key, :string
    add_index :text_parts, :text_key
  end
end

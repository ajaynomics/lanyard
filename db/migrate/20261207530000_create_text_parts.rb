# A later part of a long text, waiting for its job (TextPart), so the queue
# holds neither the number nor the words.
class CreateTextParts < ActiveRecord::Migration[8.2]
  def change
    create_table :text_parts do |t|
      t.references :agent, null: false, foreign_key: { on_delete: :cascade }
      t.references :dispatch, foreign_key: { on_delete: :nullify }
      t.text :to, null: false
      t.text :body, null: false
      t.integer :tries, null: false, default: 1
      t.boolean :last, null: false, default: false
      t.timestamps
    end
  end
end

class CreateMemoryLines < ActiveRecord::Migration[8.2]
  def change
    create_table :memory_lines do |t|
      t.references :agent, null: false, foreign_key: true
      t.string :kind, null: false
      t.string :key, null: false
      t.text :body
      t.timestamps
    end
    add_index :memory_lines, [ :agent_id, :key ]
  end
end

class CreatePages < ActiveRecord::Migration[8.2]
  def change
    create_table :pages do |t|
      t.references :agent, null: false, foreign_key: true
      t.string :title, null: false
      t.text :body, null: false
      t.string :format, null: false, default: "markdown"
      t.string :token, null: false, index: { unique: true }
      t.timestamps
    end
    add_index :pages, [ :agent_id, :title ], unique: true
  end
end

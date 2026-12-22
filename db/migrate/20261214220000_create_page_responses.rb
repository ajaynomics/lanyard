class CreatePageResponses < ActiveRecord::Migration[8.2]
  def change
    create_table :page_responses do |t|
      t.references :page, null: false, foreign_key: { on_delete: :cascade }
      t.json :fields, null: false, default: {}
      t.timestamps
    end
  end
end

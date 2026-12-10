class CreateCredentials < ActiveRecord::Migration[8.2]
  def change
    create_table :credentials do |t|
      t.references :owner, polymorphic: true, null: false, index: false
      t.string :kind, null: false
      t.string :name, null: false
      t.text :secret, null: false
      t.timestamps
    end
    add_index :credentials, %i[ owner_type owner_id kind name ], unique: true
  end
end

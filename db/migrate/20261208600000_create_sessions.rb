# Who is signed in, on which browser or phone (Session): the cookie names a
# row, and signing out deletes it, so a copy of the cookie signs nobody in.
class CreateSessions < ActiveRecord::Migration[8.2]
  def change
    create_table :sessions do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }
      t.string :email, null: false
      t.timestamps
    end
  end
end

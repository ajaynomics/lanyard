class CreateWaitlistEntries < ActiveRecord::Migration[8.2]
  def change
    create_table :waitlist_entries do |t|
      t.string :email, null: false, index: { unique: true }
      t.datetime :created_at, null: false
    end
  end
end

# Each of the install's Telnyx numbers with the messaging profile of its own
# that telnyx:profiles gave it (Telnyx.give_profile), so a STOP to it blocks it
# alone. Kept with the number, not an agent: its opt-outs stay for whoever takes it next.
class CreateTelnyxNumbers < ActiveRecord::Migration[8.2]
  def change
    create_table :telnyx_numbers do |t|
      t.string :number, null: false
      t.string :messaging_profile_id, null: false
      t.timestamps
    end
    add_index :telnyx_numbers, :number, unique: true
  end
end

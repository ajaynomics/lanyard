# A text an agent has answered by voip.ms's id (Agent::IncomingText#helped):
# the unique index lets only one of two workers holding the same text claim it.
class CreateReceivedTexts < ActiveRecord::Migration[8.2]
  def change
    create_table :received_texts do |t|
      t.references :agent, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :sms_id, null: false
      t.timestamps
    end
    add_index :received_texts, %i[ agent_id sms_id ], unique: true
  end
end

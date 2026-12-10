class CreateVoiceCallReports < ActiveRecord::Migration[8.2]
  def change
    create_table :agent_voice_call_reports do |t|
      t.references :voice_call, null: false, index: { unique: true }, foreign_key: { to_table: :agent_voice_calls }
      t.integer :workspace_id, null: false
      t.integer :actor_id, null: false
      t.boolean :matched_at_answer, null: false, default: false
      t.datetime :captured_at
      t.text :transcript
      t.boolean :incomplete, null: false, default: false
      t.datetime :claimed_at
      t.text :summary
      t.datetime :settled_at
      t.datetime :posted_at
      t.timestamps
    end
  end
end

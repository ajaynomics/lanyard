# Voicemails recorded by Telnyx TeXML for an agent's number (Telnyx::RecordingsController,
# TelnyxVoicemailSweepJob). Additive table, rollback-safe for pre-T2 releases.
# Deduplicated on both Telnyx recording_sid and call_session_id so webhook retries and
# safety-net sweeps never deliver the same voicemail twice.
class CreateVoicemails < ActiveRecord::Migration[8.2]
  def change
    create_table :voicemails do |t|
      t.references :agent, null: false, foreign_key: { on_delete: :cascade }
      t.string :recording_sid, null: false
      t.string :call_session_id
      t.string :call_sid
      t.string :from_number
      t.integer :duration_seconds
      t.text :transcript
      t.string :transcription_status
      t.datetime :recorded_at
      t.datetime :telnyx_deleted_at
      t.datetime :delivered_at
      t.timestamps
    end

    add_index :voicemails, :recording_sid, unique: true
    add_index :voicemails, :call_session_id, unique: true, where: "call_session_id IS NOT NULL"
  end
end

class BindCallerAssertionsToVoiceCalls < ActiveRecord::Migration[8.2]
  def change
    add_column :agent_voice_calls, :caller_assertion_digest, :string
    add_column :agent_voice_calls, :matched_workspace_id, :integer
    add_index :agent_voice_calls, :caller_assertion_digest, unique: true
  end
end

class AddEndCallReasonToAgentVoiceCalls < ActiveRecord::Migration[8.2]
  def change
    add_column :agent_voice_calls, :end_call_reason, :string
  end
end

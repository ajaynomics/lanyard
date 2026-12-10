class BindVoiceCallsToMatchedMembership < ActiveRecord::Migration[8.2]
  def change
    add_column :agent_voice_calls, :matched_membership_id, :integer
  end
end

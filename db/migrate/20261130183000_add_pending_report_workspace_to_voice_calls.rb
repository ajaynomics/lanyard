class AddPendingReportWorkspaceToVoiceCalls < ActiveRecord::Migration[8.2]
  def change
    add_reference :agent_voice_calls, :pending_report_workspace, foreign_key: { to_table: :workspaces }
  end
end

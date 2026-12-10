class AddDiagnosticsToVoiceCallReports < ActiveRecord::Migration[8.2]
  def change
    add_column :agent_voice_call_reports, :diagnostics, :text
  end
end

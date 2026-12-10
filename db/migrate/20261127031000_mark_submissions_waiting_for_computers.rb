class MarkSubmissionsWaitingForComputers < ActiveRecord::Migration[8.2]
  def change
    add_column :conversation_submissions, :waiting_for_computer, :boolean, default: false, null: false
  end
end

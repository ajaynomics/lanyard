class AddFailedAtToConversationSubmissions < ActiveRecord::Migration[8.2]
  def change
    add_column :conversation_submissions, :failed_at, :datetime
  end
end

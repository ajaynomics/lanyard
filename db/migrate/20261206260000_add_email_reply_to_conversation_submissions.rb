class AddEmailReplyToConversationSubmissions < ActiveRecord::Migration[8.2]
  def change
    add_column :conversation_submissions, :email_reply, :json
    add_column :conversation_submissions, :email_replied_at, :datetime
  end
end

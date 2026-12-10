class RenameEmailReplyToAnswerBack < ActiveRecord::Migration[8.2]
  def change
    rename_column :conversation_submissions, :email_reply, :answer_back
    rename_column :conversation_submissions, :email_replied_at, :answered_back_at
  end
end

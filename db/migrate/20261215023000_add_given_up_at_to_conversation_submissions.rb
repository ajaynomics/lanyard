class AddGivenUpAtToConversationSubmissions < ActiveRecord::Migration[8.2]
  def change
    # When a send past its hour, or refused for good, was given up (Conversation::Submission#give_up).
    add_column :conversation_submissions, :given_up_at, :datetime

    # answered_back_at means its sender was answered; one with no sender to answer (no answer_back)
    # was only given up.
    up_only do
      execute <<~SQL
        UPDATE conversation_submissions SET given_up_at = answered_back_at, answered_back_at = NULL
        WHERE answer_back IS NULL
      SQL
    end
  end
end

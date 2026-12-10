class AddComputerRetriesToConversations < ActiveRecord::Migration[8.2]
  def change
    add_column :conversations, :computer_retries, :integer, default: 0, null: false
    add_column :conversations, :computer_retry_at, :datetime
  end
end

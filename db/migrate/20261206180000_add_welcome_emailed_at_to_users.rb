class AddWelcomeEmailedAtToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :welcome_emailed_at, :datetime
    # Everyone welcomed already got the email with the text (Agent::Welcome).
    up_only { execute "UPDATE users SET welcome_emailed_at = welcomed_at" }
  end
end

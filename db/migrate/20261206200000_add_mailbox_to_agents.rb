class AddMailboxToAgents < ActiveRecord::Migration[8.2]
  def change
    # When her own mailbox was made on the mail host (Agent::Mailbox); its password is caldav_password.
    add_column :agents, :mailbox_created_at, :datetime
    # When her owner was shown that password, once, to add her calendar to a phone.
    add_column :agents, :caldav_password_revealed_at, :datetime
    # The link to her read-only calendar feed (CalendarFeedsController).
    add_column :agents, :calendar_feed_token, :string
    add_index :agents, :calendar_feed_token, unique: true

    up_only do
      select_values("SELECT id FROM agents").each do |id|
        execute "UPDATE agents SET calendar_feed_token = #{quote(SecureRandom.base58(24))} WHERE id = #{id.to_i}"
      end
    end
  end
end

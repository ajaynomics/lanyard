class AddAdmittedAtToWaitlistEntries < ActiveRecord::Migration[8.2]
  def change
    add_column :waitlist_entries, :admitted_at, :datetime
  end
end

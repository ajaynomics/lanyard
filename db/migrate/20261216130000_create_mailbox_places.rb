# Where the install's catch-all box has been read to (MailboxPlace), kept with
# the mail it brought in. In the cache, its loss read the whole box again from
# its first message (Lanyard, GlitchTip 2544).
class CreateMailboxPlaces < ActiveRecord::Migration[8.2]
  def change
    create_table :mailbox_places do |t|
      t.string :name, null: false, index: { unique: true }
      t.bigint :validity
      t.bigint :last_uid, null: false, default: 0
      t.timestamps
    end
  end
end

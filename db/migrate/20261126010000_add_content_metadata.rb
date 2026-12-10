# What SQL read from a message's or a document's words, kept beside them. Each
# is nullable: a row from before reads as it did, and a process still on the
# release before writes rows without them.
class AddContentMetadata < ActiveRecord::Migration[8.2]
  def change
    add_column :document_versions, :body_characters, :integer
    add_column :messages, :list_preview, :boolean
    add_column :messages, :concourse_mail, :boolean
  end
end

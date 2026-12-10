class AddNewEntriesAndFilesToSignInLinks < ActiveRecord::Migration[8.2]
  def change
    # A link may make its entry (Tool::AskOutsideForSignIn given a site): no entry yet, and the site it is for.
    change_column_null :sign_in_links, :entry_id, true
    add_column :sign_in_links, :address, :string
    # What the person attached, sealed (SignInLink#files): each file's name, type, size and bytes.
    add_column :sign_in_links, :files, :text
  end
end

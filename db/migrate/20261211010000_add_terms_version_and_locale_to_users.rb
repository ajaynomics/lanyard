class AddTermsVersionAndLocaleToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :terms_version, :string
    add_column :users, :terms_locale, :string
  end
end

# The street address a person gives signing up (SignUp): it places them, for her time zone and her number's area code.
class AddAddressToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :address, :string
  end
end

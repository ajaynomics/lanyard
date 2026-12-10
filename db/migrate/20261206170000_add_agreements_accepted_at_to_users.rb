class AddAgreementsAcceptedAtToUsers < ActiveRecord::Migration[8.2]
  def change
    # When a person ticked each of the sign-up card's agreements (SignUp). Nobody here before it has.
    add_column :users, :emergency_notice_accepted_at, :datetime
    add_column :users, :terms_accepted_at, :datetime
  end
end

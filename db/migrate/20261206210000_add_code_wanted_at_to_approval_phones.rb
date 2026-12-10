class AddCodeWantedAtToApprovalPhones < ActiveRecord::Migration[8.2]
  def change
    # When a screen with the code box asked for the code (ApprovalPhone#want_code): only then does a held code go.
    add_column :approval_phones, :code_wanted_at, :datetime
  end
end

class RemoveCodeWantedAtFromApprovalPhones < ActiveRecord::Migration[8.2]
  def change
    # The screen with the code box sends the code itself (ApprovalPhone#text_held_code); nothing waits on this.
    remove_column :approval_phones, :code_wanted_at, :datetime
  end
end

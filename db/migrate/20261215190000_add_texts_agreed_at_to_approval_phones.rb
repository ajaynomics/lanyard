# When the person agreed to texts on this cell. The sign-up consent box sets it next.
class AddTextsAgreedAtToApprovalPhones < ActiveRecord::Migration[8.2]
  def change
    add_column :approval_phones, :texts_agreed_at, :datetime
  end
end

class AddCodeSendFailedAtToApprovalPhones < ActiveRecord::Migration[8.2]
  def change
    add_column :approval_phones, :code_send_failed_at, :datetime
  end
end

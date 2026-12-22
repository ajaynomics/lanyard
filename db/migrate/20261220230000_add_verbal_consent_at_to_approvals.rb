class AddVerbalConsentAtToApprovals < ActiveRecord::Migration[8.2]
  def change
    add_column :approvals, :verbal_consent_at, :datetime
  end
end

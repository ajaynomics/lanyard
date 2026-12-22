class AddOnboardingNudgedAtToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :onboarding_nudged_at, :datetime
  end
end

# When an owner on the basic plan last had the daily line under a reply asking her to connect her own Claude plan (Agent::BasicPlan.daily).
class AddPlanNudgedAtToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :plan_nudged_at, :datetime
  end
end

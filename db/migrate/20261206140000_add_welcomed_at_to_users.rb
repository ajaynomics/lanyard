class AddWelcomedAtToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :welcomed_at, :datetime
    # Everyone here before the welcome has met their agent already (Welcome).
    up_only { execute "UPDATE users SET welcomed_at = CURRENT_TIMESTAMP" }
  end
end

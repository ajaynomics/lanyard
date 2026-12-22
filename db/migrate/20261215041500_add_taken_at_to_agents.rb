class AddTakenAtToAgents < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :taken_at, :datetime
  end
end

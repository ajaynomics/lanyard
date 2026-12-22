class AddAssigneeToAgents < ActiveRecord::Migration[8.2]
  def change
    add_reference :agents, :assignee, foreign_key: { to_table: :users, on_delete: :nullify }
  end
end

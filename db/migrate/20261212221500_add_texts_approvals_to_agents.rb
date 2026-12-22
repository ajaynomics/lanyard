class AddTextsApprovalsToAgents < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :texts_approvals, :boolean, default: false, null: false
  end
end

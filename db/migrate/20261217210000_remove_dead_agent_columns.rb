# Ignored by Agent since 25 Nov (8a03e5413), so no running worker reads them.
class RemoveDeadAgentColumns < ActiveRecord::Migration[8.2]
  def change
    remove_column :agents, :asks_every_instruction_change, :boolean, default: true, null: false
    remove_column :agents, :promotes_found_tools, :boolean, default: false, null: false
  end
end

# The numbers that texted an agent STOP (Agent::IncomingText): she texts them nothing until they text START.
class AddTextsStoppedToAgents < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :texts_stopped, :json, default: [], null: false
  end
end

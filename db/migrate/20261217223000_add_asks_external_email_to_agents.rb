class AddAsksExternalEmailToAgents < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :asks_external_email, :boolean, default: false, null: false
  end
end

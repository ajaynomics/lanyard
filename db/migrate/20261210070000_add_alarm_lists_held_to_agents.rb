# Each own list the clock could not read, by name, and the moment it is read again from (AlarmMailerJob).
class AddAlarmListsHeldToAgents < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :alarm_lists_held, :json, default: {}, null: false
  end
end

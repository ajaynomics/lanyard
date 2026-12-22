class AddFullAccessToAgentCalendarServers < ActiveRecord::Migration[8.2]
  def change
    add_column :agent_calendar_servers, :full_access, :boolean, default: false, null: false
  end
end

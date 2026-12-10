# An agent's own page is at /:username/agents/:handle. Each agent takes a
# handle from its name, numbered past one its person's older agent already
# has (ada, ada-2), so it is unique among the agents its person made. Left
# nullable: an agent made by the old code during a rolling deploy takes its
# handle on its next save.
class AddHandleToAgents < ActiveRecord::Migration[8.2]
  def up
    add_column :agents, :handle, :string
    taken = Hash.new { |handles, user_id| handles[user_id] = Set.new }
    select_rows("SELECT id, user_id, name FROM agents ORDER BY id").each do |id, user_id, name|
      base = name.to_s.parameterize.first(40).delete_suffix("-").presence || "assistant"
      handle = (1..).lazy.map { it == 1 ? base : "#{base}-#{it}" }.find { !taken[user_id].include?(it) }
      taken[user_id] << handle
      update("UPDATE agents SET handle = #{connection.quote(handle)} WHERE id = #{id.to_i}")
    end
    add_index :agents, %i[ user_id handle ], unique: true
  end

  def down
    remove_index :agents, %i[ user_id handle ]
    remove_column :agents, :handle
  end
end

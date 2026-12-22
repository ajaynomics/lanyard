# A placed call outlives its deleted agent by OutboundCall::KEPT_AFTER_AGENT, out of any thread (the agent's
# threads and cards go with it), stamped with when the agent went.
class KeepOutboundCallsAfterAgent < ActiveRecord::Migration[8.2]
  def change
    change_column_null :outbound_calls, :invocation_id, true
    add_column :outbound_calls, :agent_deleted_at, :datetime
    add_index :outbound_calls, :agent_deleted_at
  end
end

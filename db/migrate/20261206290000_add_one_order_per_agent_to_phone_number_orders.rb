# One number ordered per agent (PhoneNumberOrder.for), whatever the timing of
# its jobs: a failed order may be followed by another, and a spare has no agent.
# Two orders already standing for one agent stop the migration, by name, to be
# settled by hand, as each may be a number paid for.
class AddOneOrderPerAgentToPhoneNumberOrders < ActiveRecord::Migration[8.2]
  def up
    agents = select_values(<<~SQL)
      SELECT agent_id FROM phone_number_orders
      WHERE agent_id IS NOT NULL AND state <> 'failed' GROUP BY agent_id HAVING COUNT(*) > 1
    SQL
    raise "Agents #{agents.join(", ")} each have more than one phone number order standing; settle them first" if agents.any?

    add_index :phone_number_orders, :agent_id, unique: true, where: "state <> 'failed'", name: "index_phone_number_orders_one_per_agent"
  end

  def down
    remove_index :phone_number_orders, name: "index_phone_number_orders_one_per_agent"
  end
end

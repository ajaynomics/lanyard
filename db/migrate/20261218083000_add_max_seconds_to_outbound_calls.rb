# What a self-serve assistant's call was granted of its monthly minutes (Tool::PlaceCall), in seconds: the bridge
# hangs up at it. Nil for a call with no cap (an ordinary workspace's, or one made before); 0 once a call that
# dialled nothing gives its grant back (OutboundCall#close).
class AddMaxSecondsToOutboundCalls < ActiveRecord::Migration[8.2]
  def change
    add_column :outbound_calls, :max_seconds, :integer
  end
end

# The line a placed call went out on (Tool::PlaceCall): the calling agent's
# own number, country code first. Calls made before have none.
class AddFromNumberToOutboundCalls < ActiveRecord::Migration[8.2]
  def change
    add_column :outbound_calls, :from_number, :string
  end
end

require "test_helper"

# A call's row may outlive its thread (invocation_id nullable), stamped with when its agent went.
class KeepOutboundCallsAfterAgentTest < ActiveSupport::TestCase
  test "a call may have no invocation, and says when its agent was deleted" do
    columns = OutboundCall.columns_hash
    assert columns.fetch("invocation_id").null
    assert_equal :datetime, columns.fetch("agent_deleted_at").type
    assert ActiveRecord::Base.connection.index_exists?(:outbound_calls, :agent_deleted_at)
  end
end

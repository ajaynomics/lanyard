require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# An agent's address is its name and its person's handle, unique as a whole:
# another person's Jane is jane.robin@, never jane-2. Only the same person's
# second Jane is numbered, before the handle: jane2.maya@.
class Agent::OwnerAddressTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @maya = create_user(name: "Maya").tap { it.update!(username: "maya") }
    @robin = create_user(name: "Robin").tap { it.update!(username: "robin") }
  end

  test "another person's Jane is jane at their handle, with no number" do
    maya_jane = @maya.start_agent("Jane")
    robin_jane = @robin.start_agent("Jane")

    assert_equal "jane.maya", maya_jane.email_name
    assert_equal "jane.robin", robin_jane.email_name
    assert_equal "jane.robin", robin_jane.email_local_part
  end

  test "the same person's second Jane is numbered before the handle" do
    @maya.start_agent("Jane")

    assert_equal "jane2.maya", @maya.start_agent("Jane").email_name
  end
end

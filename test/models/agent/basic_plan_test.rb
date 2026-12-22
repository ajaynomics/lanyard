require "test_helper"

# Every credential an owner can have is named on her screen as she knows it (Agent::BasicPlan::OWN_NAMES), so a
# new kind can't reach an owner unnamed, or by Credential.named's words.
class Agent::BasicPlanTest < ActiveSupport::TestCase
  test "every credential kind has an owner's name" do
    assert_empty Credential.kinds.keys - Agent::BasicPlan::OWN_NAMES.keys
  end
end

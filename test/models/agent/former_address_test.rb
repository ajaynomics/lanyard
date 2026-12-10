require "test_helper"
require_relative "../../test_helpers/stored_agent_test_helper"

class Agent::FormerAddressTest < ActiveSupport::TestCase
  include StoredAgentTestHelper

  test "renaming an agent reserves its whole former address" do
    user = User.create!(oidc_sub: "address-owner", email: "address@example.com")
    agent = stored_agent(user, name: "Travel", email_name: "travel.plans")
    rival = stored_agent(user, name: "Scout", email_name: "scout")

    agent.update!(email_name: "voyage")

    assert_equal [ "travel.plans" ], agent.reload.former_email_names
    assert_equal [ agent ], user.personal_workspace.agents.once_at("travel.plans").to_a
    assert_empty user.personal_workspace.agents.once_at("travel")
    assert_not rival.update(email_name: "travel.plans")
    assert_includes rival.errors[:email_name], "was another agent’s"
    assert_equal "scout", rival.reload.email_name
  end
end

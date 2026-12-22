require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "support/outbound"

# The eval recorder itself: a text the app hands to voip.ms is kept whole with
# its recipient and never reaches the network; mail is ActionMailer's test
# deliveries; assert_outbound checks the exact set.
class OutboundSupportEvalTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EvalOutbound

  setup do
    record_outbound
    @agent = create_user(name: "Alice").agents.sole
    @agent.update!(phone_number: "6475550123")
  end

  teardown { stop_recording_outbound }

  test "a text is recorded whole, to its recipient, and nothing else went out" do
    texted_before(@agent, "4165550100") # it texted her first, so hers needs no consent (Agent::FirstTextConsent)
    @agent.text(to: "4165550100", body: "Hello.\nSecond line.")

    assert_outbound sms: [ { to: "4165550100", from: "6475550123", body: "Hello.\nSecond line." } ]
    assert_raises(Minitest::Assertion) { assert_outbound }
  end
end

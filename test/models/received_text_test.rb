require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# One row per text an agent claims, by voip.ms's id: the unique index decides
# which of two workers holding the same text claims it, whatever the timing.
class ReceivedTextTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "the same text claimed twice for one agent is refused by the database" do
    agent = create_user(name: "Robin").agents.sole
    agent.received_texts.create!(sms_id: "700")

    assert_raises(ActiveRecord::RecordNotUnique) { agent.received_texts.create!(sms_id: "700") }
  end

  test "the same id at two agents is two texts" do
    robins, kims = %w[ Robin Kim ].map { create_user(name: it).agents.sole }
    robins.received_texts.create!(sms_id: "700")

    assert kims.received_texts.create!(sms_id: "700").persisted?
  end
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A number's STOP list moves with the number, so only one record holds it: the
# agent while she has the number, its order row while it is a spare. STOP and
# START sent to a spare are kept on the spare, and the agent who takes it next
# texts no one who stopped it.
class PhoneNumberOrderTextsStoppedTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  MOBILE = "6045550199"
  NUMBER = "4165550100"

  setup do
    install_voipms_settings
    @forms = stub_voipms
    @spare = PhoneNumberOrder.create!(number: NUMBER, state: "spare")
    @taker = create_user(name: "Bea", email: "bea@example.test").agents.sole
  end

  teardown { remove_voipms_settings }

  test "a STOP sent to agent A still holds when A is deleted and agent B takes the number" do
    before = create_user(name: "Ada", email: "ada@example.test").agents.sole
    assert_equal NUMBER, PhoneNumberOrder.take_spare(before)
    before.update!(phone_number: NUMBER)
    deliver "STOP", to: NUMBER
    assert before.reload.texts_stopped?(MOBILE)

    before.destroy!

    assert_equal [ "spare", [ MOBILE ] ], [ @spare.reload.state, @spare.texts_stopped ], "the spare keeps the list"
    assert_equal NUMBER, PhoneNumberOrder.take_spare(@taker)
    assert @taker.reload.texts_stopped?(MOBILE), "the next agent texts no one who stopped the number"
    assert_equal [], @spare.reload.texts_stopped, "only one record holds the list"
  end

  test "a STOP sent to a spare holds once the spare is given out, and texts no one" do
    deliver "STOP", to: NUMBER

    assert_equal [ MOBILE ], @spare.reload.texts_stopped
    assert_empty @forms.select { it["method"] == "sendSMS" }, "a spare has no agent to answer from"
    assert_equal NUMBER, PhoneNumberOrder.take_spare(@taker)
    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [], @spare.reload.texts_stopped
  end

  test "a START sent to a spare clears that number's STOP, and only that one" do
    @spare.update!(texts_stopped: [ MOBILE, "6045550188" ])

    deliver "START", to: NUMBER

    assert_equal [ "6045550188" ], @spare.reload.texts_stopped
  end

  test "an ordinary text to a spare still went nowhere, and is reported so" do
    assert_error_reported(Agent::IncomingText::UnassignedNumber) { deliver "Hello?", to: NUMBER }

    assert_equal [], @spare.reload.texts_stopped
  end

  test "a STOP to an agent whose number an admin set by hand, still listed as a spare, stops her texting" do
    @taker.update!(phone_number: NUMBER)

    deliver "STOP", to: NUMBER

    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [], @spare.reload.texts_stopped
  end

  test "a spare an admin gives an agent by hand carries its STOP list to her" do
    @spare.update!(texts_stopped: [ MOBILE ])

    PhoneNumberOrder.taken_by_hand(NUMBER, @taker)

    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [ "ordered", [] ], [ @spare.reload.state, @spare.texts_stopped ]
  end

  private
    def deliver(body, to:)
      received = DurableAssistants::Voipms::Received.new(from: MOBILE, to:, body:, at: Time.current)
      Agent::IncomingText.new(id: "sms-#{body}", received:).deliver
    end
end

require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# 10DLC: every text to one of her people's
# cells passes one gate, Agent#text. A cell whose box isn't ticked gets only
# its code, the carrier's STOP, START and HELP answers, and answers to texts
# sent from it; anything the agent starts goes by email instead.
class Agent::TextsAgreementTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  CELL = "6045550199"

  setup do
    install_voipms_settings
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @agent.update_column(:phone_number, "4165550123")
    @conversation = create_conversation(@agent)
    @phone = ApprovalPhone.create!(user: @user, agent: @agent, number: CELL, confirmed_at: Time.current)
    @forms = stub_voipms
  end
  teardown { remove_voipms_settings }

  test "unticked: a text the agent starts is refused and nothing goes; the code, a keyword's answer and an answer to her text go" do
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: CELL, body: "Hello from Robin") }
    assert_empty texts_in(@forms)

    her_text = submission(channel: "Text", answer_back: { "via" => "Text", "to" => CELL })
    @agent.text(to: CELL, body: "Your code", because: :code)
    @agent.text(to: CELL, body: "Help words", because: :reply)
    @agent.text(to: CELL, body: "Dentist at noon.", because: her_text)
    assert_equal [ "Your code", "Help words", "Dentist at noon." ], texts_in(@forms)
  end

  test "unticked: what answers no text of hers is refused, whatever it claims to answer" do
    routine = submission(channel: "Routine", answer_back: { "via" => "Text", "to" => CELL })
    other = submission(channel: "Text", answer_back: { "via" => "Text", "to" => "2895550188" })
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: CELL, body: "Your brief", because: routine) }
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: CELL, body: "Hi", because: other) }
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: CELL, body: "Hi", because: :anything) }
    assert_empty texts_in(@forms)
  end

  test "ticked, her cell is texted as before; a number none of her people gave is untouched by the gate" do
    @phone.update!(texts_agreed_at: Time.current)
    texted_before(@agent, "2895550188") # it texted her first, so hers needs no consent (Agent::FirstTextConsent)
    @agent.text(to: CELL, body: "Hello from Robin")
    @agent.text(to: "2895550188", body: "Your parcel is here.")
    assert_equal [ "Hello from Robin", "Your parcel is here." ], texts_in(@forms)
  end

  test "a cell given but not yet confirmed agrees to nothing either: only its code" do
    @phone.update!(confirmed_at: nil, code: "123456", code_sent_at: Time.current)
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: CELL, body: "Hello") }
    @agent.text(to: CELL, body: "Your code", because: :code)
    assert_equal [ "Your code" ], texts_in(@forms)
  end

  private
    def submission(channel:, answer_back:)
      @conversation.submissions.create!(request_id: "r-#{SecureRandom.hex(4)}", input_digest: "d", payload_digest: "d", definition_digest: "d",
        context: { "channel" => channel }, answer_back: answer_back)
    end
end

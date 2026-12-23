require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# TELNYX__TEXTS_OFF: until carriers approve the install's Telnyx numbers, an
# assistant on one is told it can't text yet and isn't offered send_text. Blank,
# or on a voip.ms number, not a character changes. Numbers are fictional.
class Agent::TelnyxTextsOffTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  TELNYX_NUMBER = "8025550162"
  VOIPMS_NUMBER = "4165550101"
  CANT = "I can't text yet. Use this chat or email me. Texting starts once the phone carriers approve my number."
  CAN = "Your phone number is (802) 555-0162; you text from it with send_text.\n\n"

  setup do
    install_voipms_settings
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ TELNYX_NUMBER ], texts_off: true)
    TelnyxNumber.create!(number: TELNYX_NUMBER, messaging_profile_id: "profile-1") # not approved: registered_at is nil
    @agent = create_user(name: "Robin").agents.sole
    @agent.update!(phone_number: TELNYX_NUMBER)
    @conversation = create_conversation(@agent)
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    remove_voipms_settings
  end

  test "on a Telnyx number she is told she can't text yet, in the approved words, and isn't offered send_text" do
    assert_includes instructions, "Your phone number is (802) 555-0162; you can't text from it yet"
    assert_includes instructions, "answer exactly: #{CANT}\n\n"
    assert_not_includes instructions, "send_text"
    assert_not_includes offered, "send_text"
  end

  test "a text she was already allowed to send is refused once the setting is on, and nothing goes" do
    allowed = @conversation.invocations.create!(task_id: "7", call_id: "c1", tool_name: "send_text", state: "approved", digest: "d",
      arguments: { "to" => "4165550199", "body" => "Friday works." })
    allowed.advance

    assert allowed.reload.failed?
    assert_equal "send_text is no longer available.", allowed.error
    assert_not_requested :any, /telnyx\.com|voip\.ms/
  end

  test "with the setting blank or false, her words and her tools are as they were" do
    [ nil, false ].each do |setting|
      with_setting(:telnyx, :texts_off, setting) do
        assert_includes instructions, CAN
        assert_not_includes instructions, "can't text"
        assert_includes offered, "send_text"
      end
    end
  end

  test "on a voip.ms number not a character or a tool changes" do
    @agent.update!(phone_number: VOIPMS_NUMBER)
    on = [ instructions, offered ]

    assert_includes on.first, "Your phone number is (416) 555-0101; you text from it with send_text.\n\n"
    assert_includes on.last, "send_text"
    assert_equal with_setting(:telnyx, :texts_off, nil) { [ instructions, offered ] }, on
  end

  test "with no number she is told nothing of texts, as before" do
    @agent.update!(phone_number: nil)
    assert_equal with_setting(:telnyx, :texts_off, nil) { instructions }, instructions
    assert_not_includes instructions, "text yet"
  end

  test "her Tools settings still list it, so no page changes" do
    assert_includes @agent.reload.available_own_tools.map(&:tool_name), "send_text"
  end

  test "her new line copied into her instructions is dropped on save, as the old one is" do
    @agent.update!(instructions: "#{@agent.identity}Be brief.")
    assert_equal "Be brief.", @agent.reload.instructions
  end

  private
    def instructions = @agent.reload.definition([])[:instructions]
    def offered = @agent.reload.toolset([]).flatten.map(&:tool_name)
end

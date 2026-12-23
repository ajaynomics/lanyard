require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# An agent's texts go through the carrier its number is on (Agent#carrier):
# Telnyx for a number in the install's Telnyx pool, voip.ms for any other.
# Every request here is a WebMock stub at a fictional number.
class Agent::CarrierTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  TELNYX_NUMBER = "6475550123"
  VOIPMS_NUMBER = "4165550101"
  TELNYX = "https://api.telnyx.com/v2/messages"

  setup do
    install_voipms_settings
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ "+1#{TELNYX_NUMBER}" ])
    @agent = create_user(name: "Robin").agents.sole
    TelnyxNumber.create!(number: TELNYX_NUMBER, messaging_profile_id: "profile-#{TELNYX_NUMBER}", registered_at: Time.current)
    texted_before(@agent, "4165550199") # it texted her first, so hers needs no consent (Agent::FirstTextConsent)
    @forms = stub_voipms
    @voipms_send = DurableAssistants::Voipms.method(:send_text)
    @telnyx_send = DurableAssistants::Telnyx.method(:send_text)
  end

  teardown do
    DurableAssistants::Voipms.define_singleton_method(:send_text, @voipms_send)
    DurableAssistants::Telnyx.define_singleton_method(:send_text, @telnyx_send)
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    remove_voipms_settings
  end

  test "an agent on a Telnyx number texts through Telnyx and never through voip.ms" do
    @agent.update!(phone_number: TELNYX_NUMBER)
    DurableAssistants::Voipms.define_singleton_method(:send_text) { |**| flunk "voip.ms was asked to send a Telnyx number's text" }
    sent = stub_request(:post, TELNYX).with(body: { from: "+1#{TELNYX_NUMBER}", to: "+14165550199", text: "Hi" }.to_json)
      .to_return(status: 200, body: { data: { id: "out-1" } }.to_json)

    assert_equal DurableAssistants::Telnyx, @agent.carrier
    assert @agent.texts?
    assert_equal "out-1", @agent.text(to: "4165550199", body: "Hi")
    assert_requested sent, times: 1
    assert_empty @forms

    with_setting(:telnyx, :api_key, nil) { assert_not @agent.texts?, "voip.ms's settings don't send a Telnyx number's texts" }
  end

  test "an agent on any other number texts through voip.ms and never through Telnyx, even with Telnyx set up" do
    @agent.update!(phone_number: VOIPMS_NUMBER)
    DurableAssistants::Telnyx.define_singleton_method(:send_text) { |**| flunk "Telnyx was asked to send a voip.ms number's text" }

    assert_equal DurableAssistants::Voipms, @agent.carrier
    assert @agent.texts?
    assert_equal 23434, @agent.text(to: "4165550199", body: "Hi")
    assert_equal [ VOIPMS_NUMBER ], @forms.map { it["did"] }
    assert_not_requested :any, /api\.telnyx\.com/

    with_setting(:telnyx, :pool, []) { assert_equal DurableAssistants::Voipms, @agent.carrier }
  end

  test "a test can't reach Telnyx: an unstubbed text from a Telnyx number is refused before it leaves" do
    @agent.update!(phone_number: TELNYX_NUMBER)
    assert_raises(WebMock::NetConnectNotAllowedError) { @agent.text(to: "4165550199", body: "Hi") }
  end

  test "an agent on an unregistered Telnyx number refuses outbound texts before any HTTP call" do
    TelnyxNumber.find_by!(number: TELNYX_NUMBER).update!(registered_at: nil)
    @agent.update!(phone_number: TELNYX_NUMBER)
    assert @agent.texts?
    assert_not @agent.texts_out?
    error = assert_raises(DurableAssistants::Carrier::Error) { @agent.text(to: "4165550199", body: "Hi") }
    assert_equal :unregistered, error.reason
    assert_not_requested :any, /api\.telnyx\.com/
  end
end

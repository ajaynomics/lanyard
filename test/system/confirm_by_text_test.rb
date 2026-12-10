require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On a phone, our code text never came: /setup offers a code of its own to
# text the assistant from the cell given, shown once and never ours, and moves
# on by itself when that text arrives (ApprovalPhone.confirm_by_text), with no tap.
class ConfirmByTextSystemTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6475550157"
  NUMBER = "4165550100"

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [] }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.starter
    @agent.update_columns(name: "Robin", phone_number: NUMBER)
    @phone = ApprovalPhone.create!(user: @user, agent: @agent, number: CELL, code: "482913", code_sent_at: Time.current, attempts: 0)
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "on a phone, the screen's code texted from her cell moves /setup on by itself, and only that code is shown" do
    page.current_window.resize_to(390, 844)
    visit setup_path
    assert_selector "h1", text: "Robin just texted you a code."
    assert_text "Didn’t get our text? From your mobile, text #{@phone.code_to_text} to Robin at (416) 555-0100."
    assert_selector "strong", text: @phone.code_to_text, count: 1
    assert_text "This is a different code from ours. Once it arrives, this screen moves on by itself."
    assert_equal 1, page.html.scan(@phone.code_to_text).size, "the screen's code, once"
    refute_includes page.html, @phone.code, "never the code we texted"
    assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"

    # As voip.ms lists it by its id (ApprovalTextReplyJob): only a text read back confirms.
    TextReceiveJob.perform_now(1, read_back: true, from: CELL, to: NUMBER, body: @phone.code_to_text, at: Time.current)

    assert_selector "h1", text: "Check your phone and your email."
    assert @phone.reload.confirmed?
  end
end

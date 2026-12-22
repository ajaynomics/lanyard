require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# voip.ms refused her code three times (ApprovalPhoneCodeJob): /setup says so,
# once, beside the resend that sends a new one.
class CodeSendFailedTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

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
    @user.starter.update_columns(name: "Robin", phone_number: "4165550100")
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "on a phone, a code that could not be sent is said once, above the button that sends a new one" do
    ApprovalPhone.create!(user: @user, agent: @user.starter, number: "6475550157", code: "482913", code_sent_at: Time.current, code_send_failed_at: Time.current)
    page.current_window.resize_to(390, 844)
    visit setup_path

    assert_text "We couldn’t text your code. Send a new one below. Or text the code on this screen to Robin.", count: 1
    assert_button "Didn’t get it? Send a new code"
    assert_operator find("p", text: "We couldn’t text your code.").rect.y, :<, find_button("Didn’t get it? Send a new code").rect.y
  end

  # A new code asked for is not yet a failed one, whether or not its text has gone.
  test "after Send a new code, the screen reloaded before the text goes says nothing of the old failure" do
    ApprovalPhone.create!(user: @user, agent: @user.starter, number: "6475550157", code: "482913", code_sent_at: Time.current, code_send_failed_at: Time.current)
    visit setup_path
    assert_text "We couldn’t text your code."

    click_on "Didn’t get it? Send a new code"
    assert_text "Sent. Check your texts."
    assert_enqueued_jobs 1, only: ApprovalPhoneCodeJob
    visit setup_path
    assert_selector "h1", text: "Robin just texted you a code."
    assert_no_text "We couldn’t text your code."
  end

  test "a code that was sent says nothing of a failure" do
    ApprovalPhone.create!(user: @user, agent: @user.starter, number: "6475550157", code: "482913", code_sent_at: Time.current)
    visit setup_path

    assert_button "Didn’t get it? Send a new code"
    assert_no_text "We couldn’t text your code."
  end
end

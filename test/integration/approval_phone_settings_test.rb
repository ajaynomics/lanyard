require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Settings, Account: where the person gives the mobile their approvals are
# texted to, confirms it with the code one of their agents texts, and stops it.
class ApprovalPhoneSettingsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @agent.update_column(:phone_number, "4165550123")
    @texts = stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a number, the code texted to it, and the number confirmed; then stopped" do
    get settings_account_path
    assert_select "#approval_phone_title", "Approvals by text"
    assert_select "#approval_phone input[type=tel]"

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } } }
    assert_redirected_to settings_account_path(anchor: "approval_phone")
    code = @user.reload.approval_phone.code
    assert_equal [ [ "4165550123", "6045550199" ] ], @texts.map { it.values_at("did", "dst") }.uniq
    assert_includes texts_in(@texts).sole, code

    get settings_account_path
    assert_select "#approval_phone .ui-group__help", "We texted a code to (604) 555-0199."
    assert_select "#approval_phone button", text: "Didn’t get it? Text me a new code"

    patch settings_approval_phone_path, params: { approval_phone: { code: format("%06d", (code.to_i + 1) % 1_000_000) } }
    follow_redirect!
    assert_select "body", text: /That code doesn’t match, or it’s expired\./
    refute @user.approval_phone.reload.confirmed?

    patch settings_approval_phone_path, params: { approval_phone: { code: code } }
    assert @user.approval_phone.reload.confirmed?
    get settings_account_path
    assert_select "#approval_phone .ui-row__value", "(604) 555-0199"
    assert_select "#approval_phone button, #approval_phone input[type=submit]", text: "Stop texting me"

    delete settings_approval_phone_path
    assert_nil @user.reload.approval_phone
  end

  test "Lanyard keeps its words for the cell: approvals by text, a new code by text, and the hint in every state" do
    get settings_account_path
    assert_select "#approval_phone label[for=approval_phone_number]", "Your mobile number"
    assert_select "#approval_phone .ui-group__help", "Where should I text you for approvals? #{@agent.name} will only text when something needs your yes."

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } } }
    get settings_account_path
    assert_select "#approval_phone .ui-group__help", "Where should I text you for approvals? #{@agent.name} will only text when something needs your yes."

    patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }
    get settings_account_path
    assert_select "#approval_phone .ui-row__label", "Your mobile number"
    assert_select "#approval_phone .ui-group__help", "Where should I text you for approvals? #{@agent.name} will only text when something needs your yes."
  end

  test "self-serve: her cell, in the words of the sign-up card, and the hint in every state" do
    @agent.workspace.update!(self_serve: true)
    hint = "This is where #{@agent.name} texts you. Text her back any time. Before she sends or shares anything for you, she asks first, unless you’ve told her to always go ahead."

    get settings_account_path
    assert_select "#approval_phone[aria-label=?]", "Your cell"
    assert_select "#approval_phone h2", count: 0
    assert_equal 1, css_select("#approval_phone").text.scan("Your cell").size, "Your cell once: the row's label, no heading"
    assert_select "#approval_phone label[for=approval_phone_number]", "Your cell (#{@agent.name} texts here)"
    assert_select "#approval_phone input[type=submit][value=?]", "Text me a code"
    assert_select "#approval_phone .ui-group__help", hint

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } } }
    get settings_account_path
    assert_select "#approval_phone .ui-group__help", "Type the code #{@agent.name} texted to (604) 555-0199."
    assert_select "#approval_phone button", text: "Didn’t get it? Send a new code"
    assert_select "#approval_phone button", text: "Didn’t get it? Text me a new code", count: 0
    assert_select "#approval_phone label[for=approval_phone_number]", "Your cell (#{@agent.name} texts here)"
    assert_select "#approval_phone .ui-group__help", hint
    # One Your cell block while the code is pending, its box filled with the pending number, in settings' voice.
    assert_select "#approval_phone .ui-group__rows", count: 1
    assert_equal 1, css_select("#approval_phone").text.scan("Your cell").size, "Your cell once while the code is pending"
    assert_select "#approval_phone input#approval_phone_number[value=?]", "(604) 555-0199"
    assert_select "#approval_phone label[for=approval_phone_code]", "Code"
    assert_no_match(/\bI text/, css_select("#approval_phone").text)

    patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }
    get settings_account_path
    assert_select "#approval_phone[aria-label=?]", "Your cell"
    assert_select "#approval_phone h2", count: 0
    assert_equal 1, css_select("#approval_phone").text.scan("Your cell").size, "Your cell once: the row's label, no heading"
    assert_select "#approval_phone .ui-row__label", "Your cell"
    assert_select "#approval_phone .ui-row__label", text: "Your mobile number", count: 0
    assert_select "#approval_phone .ui-group__help", hint
  end

  test "a cell another person, in another workspace, has confirmed is confirmed here too" do
    other = create_user(name: "Kim")
    ApprovalPhone.create!(user: other, agent: other.agents.sole, number: "6045550199", confirmed_at: Time.current)

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } } }
    patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }

    assert @user.approval_phone.reload.confirmed?
    assert other.approval_phone.reload.confirmed?, "hers stays confirmed"
  end

  test "a number that isn't one says what to give, and texts nothing" do
    post settings_approval_phone_path, params: { approval_phone: { number: "12345" } }
    follow_redirect!
    assert_select "body", text: /Use a 10-digit Canadian or US mobile number\./
    assert_empty @texts
  end

  test "with no agent of theirs that texts, there is no such section, and asking for a code is refused" do
    @agent.update_column(:phone_number, nil)

    get settings_account_path
    assert_select "#approval_phone", count: 0
    post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" } }
    assert_response :not_found
    assert_nil @user.reload.approval_phone
  end
end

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
    assert_select "#approval_phone_title", "Texts"
    assert_select "#approval_phone input[type=tel]"

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" } }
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

  # 10DLC: every place a cell is given offers the same box as the sign-up card, in the approved words, unticked.
  BOX = "Yes, Durable Assistants may text me: approval requests, account notices and messages from my assistant at localhost. " \
    "Message frequency varies. Message and data rates may apply. Reply STOP to opt out, HELP for help. " \
    "We don’t share cell numbers with third parties for marketing. Terms · Privacy"
  HINT = "Optional. Tick it and she’ll text you when she needs your yes, plus account notices. Reply STOP any time to end them. " \
    "Leave it unticked and we’ll only text you the code you ask for and answers to texts you send."

  test "the cell's form here has the sign-up card's texting box, unticked, with its hint, Lanyard's and self-serve's" do
    [ false, true ].each do |self_serve|
      @agent.workspace.update!(self_serve: self_serve)
      get settings_account_path
      assert_select "#approval_phone form label", text: BOX do
        assert_select "input[type=checkbox][name=text_consent][value='1']:not([checked]):not([required])"
        assert_select "a[href='/terms']", "Terms"
        assert_select "a[href='/privacy']", "Privacy"
      end
      assert_select "#approval_phone form p.ui-group__help", HINT
    end
  end

  test "ticked here, confirming the cell has the agent text her the one confirmation; unticked, only the code" do
    { "1" => 2, nil => 1 }.each do |ticked, texts|
      @user.update_columns(welcomed_at: nil, welcome_emailed_at: nil)
      @texts.clear
      perform_enqueued_jobs do
        post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: ticked }.compact
        patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }
      end
      assert @user.approval_phone.reload.confirmed?
      assert_equal texts, @texts.size, "ticked: #{ticked.inspect}, #{texts_in(@texts).inspect}"
      # The notice says what is true of the box.
      assert_equal (ticked ? "Got it. I’ll text (604) 555-0199 when I need your yes." : "Got it. (604) 555-0199 is confirmed. Text me from it any time."),
        flash[:notice]
      assert_equal Agent::IncomingText.fill(Agent::Welcome::OPT_IN), texts_in(@texts).last if ticked
      delete settings_approval_phone_path
    end
  end

  # The box's hint, and this page's notice, say a ticked cell is texted when she
  # needs a yes. Ticked here, If I miss something picks Then text me (users.when_missed),
  # which she sees and can change in Settings, Notifications; unticked, it stays as it was. The agent's old switch is untouched.
  test "ticked here, If I miss something picks Then text me; unticked, it stays as it was" do
    post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } }
    assert @user.reload.approval_phone
    assert @user.when_missed_email?, "unticked turns nothing on"

    post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" }
    assert @user.reload.when_missed_text?, "ticked, her cards come by text"
    assert_not @agent.reload.texts_approvals?, "and the agent's old switch isn't what turns them on"

    get settings_notifications_path
    assert_select "select#user_when_missed option[selected][value=text]", "Then text me"
  end

  # Her texting agent may be another owner's, in a workspace she is a member of (User#texting_agent). Her tick
  # is her own consent and her own choice (users.when_missed); the owner's agent is left as it was.
  test "a member ticking here for another owner's shared agent agrees for her cell, picks texts for herself, and leaves that agent as it was" do
    owner = create_user(name: "Kim")
    shared = owner.agents.sole
    shared.update_column(:phone_number, "4165550188")
    shared.workspace.memberships.create!(user: @user, role: "member")
    @agent.update_column(:phone_number, nil)

    post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" }
    assert_equal shared, @user.reload.approval_phone.agent, "her code comes from the shared agent"
    assert @user.approval_phone.texts_agreed_at, "her cell agrees to texts"
    assert @user.when_missed_text?, "her own choice"
    assert_not shared.reload.texts_approvals?, "the owner's agent stays as the owner left it"
    assert owner.reload.when_missed_email?, "and so does the owner's choice"
  end

  test "Lanyard keeps its words for the cell: Texts heading, a new code by text, and the hint in every state" do
    hint = "Text #{@agent.name} from this number any time."

    get settings_account_path
    assert_select "#approval_phone label[for=approval_phone_number]", "Your mobile number"
    assert_select "#approval_phone .ui-group__help", hint
    assert_no_match(/\bI text/, css_select("#approval_phone").text)

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" } }
    get settings_account_path
    assert_select "#approval_phone .ui-group__help", hint

    patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }
    get settings_account_path
    assert_select "#approval_phone .ui-row__label", "Your mobile number"
    assert_select "#approval_phone .ui-group__help", hint
  end

  test "self-serve: her cell, in the words of the sign-up card, and the hint in every state" do
    @agent.workspace.update!(self_serve: true)
    hint = "Text #{@agent.name} from this number any time. She checks with you before she sends or shares anything you didn’t ask for, unless you told her “Always” for that person. Payments always need your yes. Sign-ins need it too, unless you chose “Always allow” for that site."

    get settings_account_path
    assert_select "#approval_phone[aria-label=?]", "Your cell"
    assert_select "#approval_phone h2", count: 0
    assert_equal 1, css_select("#approval_phone").text.scan("Your cell").size, "Your cell once: the row's label, no heading"
    assert_select "#approval_phone label[for=approval_phone_number]", "Your cell"
    assert_select "#approval_phone input[type=submit][value=?]", "Text me a code"
    assert_select "#approval_phone .ui-group__help", hint

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" } }
    get settings_account_path
    assert_select "#approval_phone .ui-group__help", "Type the code #{@agent.name} texted to (604) 555-0199."
    assert_select "#approval_phone button", text: "Didn’t get it? Send a new code"
    assert_select "#approval_phone button", text: "Didn’t get it? Text me a new code", count: 0
    assert_select "#approval_phone label[for=approval_phone_number]", "Your cell"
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

    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" } }
    patch settings_approval_phone_path, params: { approval_phone: { code: @user.reload.approval_phone.code } }

    assert @user.approval_phone.reload.confirmed?
    assert other.approval_phone.reload.confirmed?, "hers stays confirmed"
  end

  test "a number that isn't one says what to give, and texts nothing" do
    post settings_approval_phone_path, params: { approval_phone: { number: "12345" }, text_consent: "1" }
    follow_redirect!
    assert_select "body", text: /Use a 10-digit Canadian or US cell number\./
    assert_empty @texts
  end

  test "a cell outside the US and Canada, +1 or another country's, says why and where to ask, and texts nothing" do
    [ "(876) 555-0100", "+65 9234 5678", "+44 20 7946 0958" ].each do |number|
      with_setting(:app, :support_address, "help@office.example") do
        perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: number } } }
        follow_redirect!
      end
      assert_select "body", text: /We can text only US and Canadian cells for now\. To ask about yours, write to help@office\.example\./
      assert_no_match(/10-digit/, response.body, number)
      assert_nil @user.reload.approval_phone, number
    end
    assert_empty @texts
  end

  test "a cell in Toronto, the mainland US or a US territory has its code texted" do
    [ "(416) 555-0100", "(202) 555-0100", "(340) 555-0100" ].each do |number|
      perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: number } } }
      assert_redirected_to settings_account_path(anchor: "approval_phone")
      assert_equal number.delete("^0-9"), @user.reload.approval_phone.number
    end
    assert_equal 3, texts_in(@texts).size
  end

  test "with no agent of theirs that texts, there is no such section, and asking for a code is refused" do
    @agent.update_column(:phone_number, nil)

    get settings_account_path
    assert_select "#approval_phone", count: 0
    post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" }, text_consent: "1" }
    assert_response :not_found
    assert_nil @user.reload.approval_phone
  end
end

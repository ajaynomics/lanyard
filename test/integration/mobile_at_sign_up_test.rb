require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Signing up, after the handle: the person's mobile, so their first agent's
# number is bought in its area code, and its code is texted there from that
# number once the agent has it. Skipping orders nothing.
class MobileAtSignUpTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  # The sign-up card's texting box and hint.
  BOX = "Yes, Durable Assistants may text me: approval requests, account notices and messages from my assistant at localhost. " \
    "Message frequency varies. Message and data rates may apply. Reply STOP to opt out, HELP for help. " \
    "We don’t share cell numbers with third parties for marketing. Terms · Privacy"
  HINT = "Optional. Tick it and she’ll text you when she needs your yes, plus account notices. Reply STOP any time to end them. " \
    "Leave it unticked and we’ll only text you the code you ask for and answers to texts you send."

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "the handle claimed, the mobile is next; the number is bought near it, then texts its code there" do
    ordering_on do
      sign_in_via_ajent
      person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
      starter = person.agents.sole
      assert_nil starter.phone_number

      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }
      assert_redirected_to edit_mobile_path
      follow_redirect!
      assert_select "h1", "Your mobile number"
      assert_select "input[type=tel][name='approval_phone[number]']"
      # The sign-up card's texting box (10DLC), unticked, with its hint.
      assert_select "form label", text: BOX do
        assert_select "input[type=checkbox][name=text_consent][value='1']:not([checked]):not([required])"
      end
      assert_select "form p.handle__hint", HINT

      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ starter, { country: "CA", region: "BC", area_code: "604" } ]) do
        patch mobile_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" }
      end
      assert_redirected_to edit_mobile_path
      assert person.reload.approval_phone.held?
      assert_empty @texts
      follow_redirect!
      assert_select ".handle__hint", "Marco will text a code to (604) 555-0199 in a minute, from its new number."
      # True with no number yet, and for a cell whose box isn't ticked.
      assert_select ".handle__intro p", "Once Marco has a phone number, Marco texts this cell a code to confirm it’s yours. After that, you can text Marco from this cell."

      assert_select "meta[http-equiv=refresh]"

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { starter.reload.take_ordered_number("6045550100") }
      assert_equal [ person.approval_phone.reload.code_text ], texts_in(@texts), "the number landing texts the code from it"
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { get edit_mobile_path }
      code = person.approval_phone.reload.code
      assert_equal [ [ "6045550100", "6045550199" ] ], @texts.map { it.values_at("did", "dst") }.uniq
      assert_includes texts_in(@texts).sole, code, "the page with the code box texts no second"

      patch settings_approval_phone_path, params: { approval_phone: { code: code } }
      assert person.approval_phone.reload.confirmed?
    end
  end

  test "skipping the mobile orders nothing, and goes on: a number waits for a mobile (Agent#ready_for_number?)" do
    ordering_on do
      sign_in_via_ajent
      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }
      starter = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch mobile_path, params: { skip: 1 } }
      assert_response :see_other
      assert_not_equal edit_mobile_path, URI(response.location).path
    end
  end

  test "a number that isn't one says what to give, and holds nothing" do
    ordering_on do
      sign_in_via_ajent
      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch mobile_path, params: { approval_phone: { number: "12345" }, text_consent: "1" } }
      follow_redirect!
      assert_select "body", text: /Use a 10-digit Canadian or US cell number\./
      assert_nil User.find_by!(oidc_sub: "42").approval_phone # tenancy-ok: the test reads the person it signed in
    end
  end

  test "a cell outside the US and Canada, +1 or another country's, says why and where to ask, and holds or orders nothing" do
    ordering_on do
      sign_in_via_ajent
      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }

      [ "(876) 555-0100", "+65 9234 5678", "+44 20 7946 0958" ].each do |number|
        with_setting(:app, :support_address, "help@office.example") do
          assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch mobile_path, params: { approval_phone: { number: number } } }
          follow_redirect!
        end
        assert_select "body", text: /We can text only US and Canadian cells for now\. To ask about yours, write to help@office\.example\./
        assert_no_match(/10-digit/, response.body, number)
        assert_nil User.find_by!(oidc_sub: "42").approval_phone, number # tenancy-ok: the test reads the person it signed in
      end
    end
  end

  test "a cell in a US territory is taken as one in the US or Canada is" do
    ordering_on do
      sign_in_via_ajent
      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }

      patch mobile_path, params: { approval_phone: { number: "+1 (787) 555-0100" } }
      assert_redirected_to edit_mobile_path
      assert_equal "7875550100", User.find_by!(oidc_sub: "42").approval_phone.number # tenancy-ok: the test reads the person it signed in
    end
  end

  # The code confirmed on /mobile goes on to where sign-in was going, root for someone new
  # (Authentication#start_session_for keeps it while she claims a username), not to Settings. It says so there with
  # Settings' own notice for the box: no new words.
  test "the mobile's code confirmed, sign-up goes on to where it was going, saying so as Settings does" do
    { "1" => [ "(604) 555-0199", "Got it. I’ll text (604) 555-0199 when I need your yes." ],
      nil => [ "(604) 555-0198", "Got it. (604) 555-0198 is confirmed. Text me from it any time." ] }.each do |ticked, (cell, notice)|
      ordering_on do
        who = ticked ? "ticked" : "unticked"
        sign_in_via_ajent(subject: who, email: "#{who}@example.test")
        person = User.find_by!(oidc_sub: who) # tenancy-ok: the test reads the person it signed in
        patch username_path, params: { user: { username: who }, agent: { name: "Marco" } }
        patch mobile_path, params: { approval_phone: { number: cell }, text_consent: ticked }.compact
        perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { person.starter.reload.take_ordered_number(ticked ? "6045550101" : "6045550102") }

        code = person.approval_phone.reload.code
        patch settings_approval_phone_path, params: { approval_phone: { code: code == "000000" ? "111111" : "000000" }, mobile: 1 }
        assert_redirected_to edit_mobile_path
        assert_nil flash[:notice], "a refused code is said on the page, no Got it"

        patch settings_approval_phone_path, params: { approval_phone: { code: code }, mobile: 1 }
        assert_redirected_to edit_mobile_path
        follow_redirect!
        assert_redirected_to root_path
        assert person.approval_phone.reload.confirmed?
        follow_redirect!
        assert_select "#flash .flash[role=status] .flash__message", notice
      end
    end
  end

  # What the /mobile box records (mobiles_controller.rb:24).
  test "ticked on /mobile, the cell agrees to texts; unticked, it doesn't" do
    ordering_on do
      sign_in_via_ajent
      person = User.find_by!(oidc_sub: "42") # tenancy-ok: the person it signed in
      patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco" } }
      patch mobile_path, params: { approval_phone: { number: "(604) 555-0199" }, text_consent: "1" }
      assert person.reload.approval_phone.texts_agreed?
      person.approval_phone.destroy!
      patch mobile_path, params: { approval_phone: { number: "(604) 555-0199" } }
      assert_not person.reload.approval_phone.texts_agreed?
    end
  end

  private
    def ordering_on(&block)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 5) do
          with_setting(:voipms, :order_routing, "account:100001_agents") do
            with_setting(:voipms, :order_pop, "16", &block)
          end
        end
      end
    end
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Signing up, after the handle: the person's mobile, so their first agent's
# number is bought in its area code, and its code is texted there from that
# number once the agent has it. Skipping orders nothing.
class MobileAtSignUpTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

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

      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ starter, { country: "CA", region: "BC", area_code: "604" } ]) do
        patch mobile_path, params: { approval_phone: { number: "(604) 555-0199" } }
      end
      assert_redirected_to edit_mobile_path
      assert person.reload.approval_phone.held?
      assert_empty @texts
      follow_redirect!
      assert_select ".handle__hint", "Marco will text a code to (604) 555-0199 in a minute, from its new number."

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

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch mobile_path, params: { approval_phone: { number: "12345" } } }
      follow_redirect!
      assert_select "body", text: /Use a 10-digit Canadian or US mobile number\./
      assert_nil User.find_by!(oidc_sub: "42").approval_phone # tenancy-ok: the test reads the person it signed in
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

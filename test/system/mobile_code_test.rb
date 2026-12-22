require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Signing up on the handle path (the card off, numbers ordered), the mobile's
# code box (MobilesController) works as /setup's does: a code refused says
# why there, and a new code can be sent from it.
class MobileCodeTest < ApplicationSystemTestCase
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

  test "at 390, a wrong code stays on the mobile's screen saying why; a new code is sent from there, the old one refused and the new one taken" do
    page.current_window.resize_to(390, 844)
    ordering_on do
      sign_in_via_ajent
      fill_in "Your assistant’s name", with: "Marco"
      fill_in "Your username", with: "maya"
      find(".handle__claim").click
      fill_in "Your mobile number", with: "(604) 555-0199"
      click_on "Text me a code"
      assert_text "Marco will text a code to (604) 555-0199 in a minute"
      assert_no_button "Didn’t get it? Send a new code", wait: 0 # nothing to send from until its number lands

      person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { person.starter.reload.take_ordered_number("6045550100") }
      first = person.approval_phone.reload.code
      visit edit_mobile_path
      assert_text "We texted a code to (604) 555-0199."

      fill_in "Code", with: wrong(first)
      click_on "Confirm"
      assert_current_path edit_mobile_path
      assert_selector "[role=alert]", text: "That code doesn’t match. Check the text and try again."

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) do
        click_on "Didn’t get it? Send a new code"
        assert_selector "[role=status]", text: "Sent. Check your texts."
      end
      second = person.approval_phone.reload.code
      assert_equal 2, texts_in(@texts).size, "a second code went: #{texts_in(@texts)}"
      assert_includes texts_in(@texts).last, second

      fill_in "Code", with: first
      click_on "Confirm"
      assert_current_path edit_mobile_path
      assert_selector "[role=alert]", text: "That code doesn’t match. Check the text and try again."
      assert_not person.approval_phone.reload.confirmed?, "the old code is refused"

      fill_in "Code", with: second
      click_on "Confirm"
      assert_no_current_path edit_mobile_path
      assert person.approval_phone.reload.confirmed?, "the new code is taken"
    end
  end

  private
    def wrong(code) = format("%06d", (code.to_i + 1) % 1_000_000)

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

require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# 10DLC: at 390 px the card shows the optional texting box
# unticked, in the approved words, with the hint under it, and nothing wider
# than the phone. Ticking it is what she agrees to. Its screenshot goes with
# the 10DLC filing: tmp/screenshots/sign-up-texts-box-390.png.
class SignUpTextsBoxTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper
  emulate_phone

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "at 390 px the texting box is unticked, in the approved words, its hint under it, and ticking it agrees" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo

      assert_selector "label", text: "Your cell"
      box = find("label", text: /\AYes, .+ may text me: approval requests, account notices and messages from my assistant at /)
      assert_includes box.text, "Message frequency varies. Message and data rates may apply. Reply STOP to opt out, HELP for help."
      assert_includes box.text, "We don’t share cell numbers with third parties for marketing. Terms · Privacy"
      assert_no_checked_field "sign_up_texts"
      assert_text "Optional. Tick it and she’ll text you when she needs your yes, plus account notices. Reply STOP any time to end them. " \
        "Leave it unticked and we’ll only text you the code you ask for and answers to texts you send."
      assert_equal 390, page.evaluate_script("document.documentElement.scrollWidth"), "nothing wider than the phone"

      page.execute_script("document.getElementById('sign_up_texts_hint').scrollIntoView({ block: 'end' })")
      FileUtils.mkdir_p(Rails.root.join("tmp/screenshots"))
      page.save_screenshot(Rails.root.join("tmp/screenshots/sign-up-texts-box-390.png").to_s)

      fill_in "sign_up_number", with: "(604) 555-0199"
      box.click
      assert_checked_field "sign_up_texts"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector ".home-card h2"
      assert User.find_by!(oidc_sub: "77").approval_phone.texts_agreed_at # tenancy-ok: the test reads the person it signed in
    end
  end

  private
    def card_on(&block)
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") do
              with_setting(:voipms, :order_pop, "16", &block)
            end
          end
        end
      end
    end
end

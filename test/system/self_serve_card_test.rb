require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The self-serve card (.handle, handle.css) on every page that uses it: on a 390px phone it keeps clear of the
# screen's edges, and on a 1280px screen a card with nothing beside its dark panel leaves no empty half.
class SelfServeCardTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    page.current_window.resize_to(1400, 1400)
  end

  test "at 390px every self-serve card keeps at least 12px from the screen's left edge, and at 1280px /setup has no empty half" do
    card_on do
      page.current_window.resize_to(390, 844)
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      assert_inset "the sign-up card"

      fill_in "sign_up_number", with: "(604) 555-0199"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector ".home-card h2"
      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

      visit edit_username_path
      assert_selector "h1", text: "Pick your handle."
      assert_inset "the username card"

      visit "/setup"
      assert_selector "h1", text: "#{person.starter.name} is getting her phone number."
      assert_inset "the /setup waiting card"

      page.current_window.resize_to(1280, 900)
      visit "/setup"
      assert_selector "h1", text: "#{person.starter.name} is getting her phone number."
      card, intro = page.evaluate_script("[ '.handle', '.handle__intro' ].map(s => document.querySelector(s).getBoundingClientRect().width)")
      assert_operator intro, :>=, card - 4, "the dark panel fills the /setup card at 1280px (card #{card}px, panel #{intro}px)"

      page.current_window.resize_to(390, 844)
      perform_enqueued_jobs(except: PhoneNumberOrderJob) { person.starter.take_ordered_number("4165550123") }
      assert_title "#{person.starter.name} just texted you a code."
      assert_selector "h1", text: "#{person.starter.name} just texted you a code."
      assert_inset "the /setup code card"
    end
  end

  private
    def assert_inset(what)
      left = page.evaluate_script("document.querySelector('.handle').getBoundingClientRect().left")
      assert_operator left, :>=, 12, "#{what} keeps at least 12px from the screen's left edge at 390px"
    end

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

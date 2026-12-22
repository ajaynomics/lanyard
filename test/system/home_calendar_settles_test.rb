require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# Her calendar on home's card (Agents::CalendarsController) always settles: to
# what she has, to "isn't set up yet", or to "didn't load", never staying at
# "Checking her calendar…". A server too slow to answer within the read's
# deadline, and a fetch the browser can't finish, each say it didn't load.
class HomeCalendarSettlesTest < ApplicationSystemTestCase
  include AgentTestHelper, CaldavTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    page.current_window.resize_to(1280, 900)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "with no calendar connected, the card says so" do
    visit root_path

    within_calendar do
      assert_selector ".home-calendar__none", text: "Her calendar isn’t set up yet."
      assert_selector ".home-calendar__none", text: "No open reminders."
      assert_no_text "Checking her"
    end
  end

  test "a calendar server slower than the read's deadline says it didn't load" do
    install_caldav(username: "agent-#{@agent.id}", password: "synthetic-dav-password-1")
    @agent.update!(caldav_username: "agent-#{@agent.id}", caldav_password: "synthetic-dav-password-1")
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return { sleep 0.25; { status: 207 } }

    had_deadline = Agent::Agenda.respond_to?(:deadline)
    original_deadline = Agent::Agenda.method(:deadline) if had_deadline
    Agent::Agenda.define_singleton_method(:deadline) { 0.05.seconds }

    visit root_path

    within_calendar do
      assert_selector ".home-calendar__none", text: "Her calendar didn’t load. Refresh to try again."
      assert_selector ".home-calendar__none", text: "Her reminders didn’t load. Refresh to try again."
      assert_no_text "Checking her"
    end
  ensure
    if had_deadline
      Agent::Agenda.define_singleton_method(:deadline, original_deadline)
    elsif Agent::Agenda.respond_to?(:deadline)
      Agent::Agenda.singleton_class.remove_method(:deadline)
    end
    remove_caldav
  end

  test "a fetch the browser can't finish says it didn't load" do
    visit root_path
    within_calendar do
      assert_selector "turbo-frame[complete]"
      assert_no_text "Checking her"
    end

    # Asked again at an address nothing answers, as a dropped connection leaves it.
    # Wait for the first frame load promise (#hasBeenLoaded) so changing src starts the retry fetch cleanly.
    page.evaluate_async_script(<<~JS, "##{dom_id(@agent, :calendar)}")
      const [ selector, done ] = arguments
      const frame = document.querySelector(selector)
      Promise.resolve(frame.loaded).then(() => {
        frame.innerHTML = "<p class='home-calendar__none'>Checking her calendar…</p>"
        frame.src = "http://127.0.0.1:9/nothing-here"
        done()
      })
    JS

    within_calendar do
      assert_selector ".home-calendar__none", text: "Her calendar didn’t load. Refresh to try again."
      assert_no_text "Checking her"
    end
  end

  private
    def within_calendar(&block) = within(".home-card##{dom_id(@agent, :home)} .home-calendar", &block)
end

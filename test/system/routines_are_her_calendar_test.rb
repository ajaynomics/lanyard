require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# GO list row 10, at a phone's width: a routine is a repeating item with an
# alarm on her assistant's own calendar (Tool::AddRoutine), never a new row
# Rails keeps. Her assistant's settings keep their Routines page for the rows
# from before, until none is left. Every name is made up; the calendar server
# is a stand-in (CaldavTestHelper).
class RoutinesAreHerCalendarTest < ApplicationSystemTestCase
  include AgentTestHelper, CaldavTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    install_caldav
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
  end

  teardown do
    remove_caldav
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    page.current_window.resize_to(1400, 1400)
  end

  test "at 390 her assistant's settings still link the Routines page for rows from before" do
    page.current_window.resize_to(390, 844)
    visit agent_page_path(@agent)

    assert_field "agent[name]", with: @agent.name
    assert_selector ".settings-nav__sections a", text: "Routines", exact_text: true, visible: :all
    assert_link "Instructions", visible: :all
  end
end

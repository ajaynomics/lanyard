require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# An assistant's own page is at her person's username and her handle
# (/maya/agents/ada), linked from her card on home; a link to her old address,
# /agents/:id, still opens it, and another person's address finds nothing.
class AgentAddressesTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "someone signs up, lands on home, her card links to her assistant at her address, an old link lands there, another's is not found" do
    other = User.create!(oidc_sub: "other", email: "jo@elsewhere.test", username: "jo") # tenancy-ok: another person, for the test
    theirs = other.start_agent("Robin")

    sign_in_via_ajent(name: "Maya Okafor")
    click_button "Claim @mayaokafor"
    assert_selector ".home-card"
    assert_current_path root_path
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person this test signed in
    address = "/mayaokafor/agents/#{agent.handle}"

    [ 390, 1280 ].each do |width|
      page.current_window.resize_to(width, 844)
      visit root_path
      within("#home_agent_#{agent.id}") do
        assert_link agent.name, href: address
        click_link agent.name
      end
      assert_current_path address
      assert_field "agent[name]", with: agent.name

      visit agent_path(agent)
      assert_current_path address
      assert_field "agent[name]", with: agent.name

      # The 404 itself is checked in the integration tests; a system test
      # shows the raised error's debug page, so check only that nothing of hers shows.
      visit "/jo/agents/#{theirs.handle}"
      assert_no_field "agent[name]"
      assert_no_text "Robin"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end

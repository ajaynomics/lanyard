require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# In a browser at a phone's width and a laptop's: a
# self-serve owner's page for her assistant in her words, with no model,
# thinking or Advanced, and Delete naming her.
class SelfServeAssistantPageSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @agent.update!(name: "Rosa")
    @agent.workspace.update!(self_serve: true)
    @agent.user.update!(username: "owner")
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's assistant page, in the approved words, at 390 and 1280" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit agent_path(@agent)
      assert_field "agent[name]", with: "Rosa"

      assert_selector "#agent_identity .ui-group__help", text: /\AA new name keeps her conversations and her address\.\z/
      assert_selector "#agent_pause .ui-group__help", text: "Pause stops her after the step she’s on. What people send her waits until you resume her."
      assert_selector "#agent_notifications > .ui-group__help", text: "Her replies always arrive without a sound. Off stops her “Needs you” emails."
      assert_selector "#agent_title_help", text: "Her job title, shown beside her name. She uses it from her next message."
      assert_selector "label[for=agent_time_zone]", text: "Her time zone"
      assert_selector "#agent_time_zone_help", text: "She keeps your hours in this time zone."
      # The titles are uppercased by CSS: matched by selector, its text ignoring case.
      assert_selector "#delete_agent_title", text: /\Adelete rosa\z/i
      assert_selector "#delete_agent_help", text: "Deleting Rosa deletes her conversations, notes, routines and documents, and everything on her computer. " \
        "Her address, #{@agent.email_address}, stops working. This can’t be undone."
      assert_selector "#delete_agent label", text: "Type Rosa to confirm"
      assert_button "Delete Rosa"

      assert_no_selector "select[name='agent[model]']", visible: :all, wait: 0
      assert_no_selector "select[name='agent[thinking_level]']", visible: :all, wait: 0
      assert_no_selector "details.settings__advanced", visible: :all, wait: 0
      assert_not page.has_text?("Thinking", wait: 0), "no Thinking at #{width}"
      assert_not page.has_text?("Advanced", wait: 0), "no Advanced at #{width}"

      select "Pacific time", from: "Her time zone"
      assert_selector "select[name='agent[time_zone]'] option[selected]", text: "Pacific time"
    end
    assert_equal "Pacific Time (Canada)", @agent.reload.time_zone
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end

require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# In a browser at a phone's width and a laptop's: a
# self-serve owner's Settings. On a laptop, the sidebar and "Pick a setting on
# the left."; on a phone, where there is no left, the list itself. Either way
# she has Your account, Connections and her assistant's page and How to reach
# her, and none of what is hidden from her.
class SelfServeSettingsSidebarSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's Settings: the sidebar and its prompt on a laptop, the list on a phone, and Your account" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit settings_path

      within(".settings__nav") do
        assert_link "Your account", href: workspace_path(@workspace)
        assert_link "Connections", href: workspace_connectors_path(@workspace)
        assert_link @agent.name, href: agent_page_path(@agent)
        # The title is uppercased by CSS: assert it by its selector and its words, any case.
        assert_selector "h2.settings-nav__title", text: /\Ayour assistant\z/i
        [ "Workspaces", "Helpers", "Usage", "Connectors" ].each { assert_not page.has_link?(it, exact: true, wait: 0), "#{it} at #{width}" }
      end
      assert_text "Need a hand? support@example.com"

      if width == 390
        assert_not page.has_text?("Pick a setting on the left.", wait: 0), "the list alone at 390"
      else
        assert_selector ".settings__pane .settings__empty", text: "Pick a setting on the left."
        assert_link "‹ Your office", href: root_path
      end

      within(".settings__nav") { click_link @agent.name }
      assert_field "agent[name]", with: @agent.name
      if width == 1280
        within(".settings__nav") do
          assert_link "How to reach her", href: agent_channels_path(@agent)
          [ "Instructions", "Skills", "Commands", "Routines", "Permissions", "Models", "Helpers", "Computer" ].each do |label|
            assert_not page.has_selector?(".settings-nav__sections a", text: label, exact_text: true, wait: 0), "#{label} at #{width}"
          end
        end
        within(".settings__nav") { click_link "Your account" }
        assert_current_path workspace_path(@workspace)
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # Your account left Settings: no sidebar, a "‹ Settings" header and her name for a title, while the other tabs
  # keep the shell. It is a Settings tab like them: the sidebar beside it, titled "<tab> · Settings".
  test "Your account sits in Settings like its other tabs: the sidebar beside it, and their kind of title" do
    [ [ 1280, 900 ], [ 390, 844 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit settings_path
      within(".settings__nav") { click_link "Your account" }

      assert_current_path workspace_path(@workspace)
      assert_selector "h1", text: @workspace.to_s
      assert_selector ".settings .settings__pane h1", text: @workspace.to_s
      assert_title(/\AYour account · Settings\b/)
      if width == 1280
        assert_selector ".settings__nav", visible: true
        within(".settings__nav") { assert_link "Your account", href: workspace_path(@workspace) }
      else
        assert_selector ".app-header__back", text: "Settings"
      end

      within(".settings__nav", visible: :all) { assert_selector "a", text: "Connections", visible: :all }
      visit workspace_connectors_path(@workspace)
      assert_title(/\AConnections · Settings\b/)
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # On a phone the assistant's tab said "‹ Your office", Your account had "‹ Settings" and a Settings link at the top
  # right, while the other tabs said "‹ Settings". Every Settings tab goes back with one "Settings" and nothing beside
  # it; How to reach her, a level below her tab, goes back to her.
  test "on a phone every Settings tab has one way back, Settings; How to reach her goes back to her" do
    page.current_window.resize_to(390, 844)
    [ workspace_path(@workspace), agent_page_path(@agent), workspace_connectors_path(@workspace), settings_account_path ].each do |path|
      visit path
      within(".app-header") do
        assert_equal [ "Settings" ], all("a", visible: true).map { it.text.strip }, "the header's links on #{path}"
        assert_selector "a.app-header__back[href='#{settings_path}']", text: "Settings"
      end
    end

    visit agent_channels_path(@agent)
    within(".app-header") { assert_equal [ @agent.name ], all("a", visible: true).map { it.text.strip } }
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end

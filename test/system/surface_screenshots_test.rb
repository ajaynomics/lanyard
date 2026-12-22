require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Doc 672 §3: pictures of what a self-serve owner sees, kept with the run as the
# /setup steps' are (setup_steps_test.rb): her home, "Your office"; an approval
# card, as Needs you opens it; and Settings, at a phone's width and a laptop's.
# Each is saved under tmp/screenshots/ once the page's own checks pass, and
# checked to be this run's picture at the window's width.
class SurfaceScreenshotsTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", failure: nil, pendingInputs: [], entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/\d+/wakes}).to_return(status: 202, body: "{}")
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Robin")
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    @started = Time.current.floor
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 800 ] ].each do |width, height|
    test "her home, Your office, at #{width}" do
      page.current_window.resize_to(width, height)
      visit root_path
      assert_title(/Your office/)
      assert_selector "#home_agent_#{@agent.id} h2", text: "Robin"
      assert_no_sideways_scroll
      assert_shot "home-#{width}"
    end

    test "an approval card, as Needs you opens it, at #{width}" do
      payload = invocation_payload(@conversation, tool: "forget_note", arguments: { "key" => "old" }, call_id: "call_card")
      Invocation.receive(@conversation, task_id: 7, call_id: "call_card", tool: "forget_note", arguments: payload[:arguments], digest: payload[:digest])
      card = @conversation.invocations.find_by!(call_id: "call_card")
      page.current_window.resize_to(width, height)
      visit approval_path(card)
      assert_selector ".approval .ui-card__title"
      assert_button "Yes, this once", exact: true
      assert_no_sideways_scroll
      assert_shot "approval-card-#{width}"
    end

    test "Settings, then Settings › You, at #{width}" do
      page.current_window.resize_to(width, height)
      visit settings_path
      assert_title(/\ASettings/)
      assert_no_sideways_scroll
      assert_shot "settings-#{width}"

      visit settings_account_path
      assert_selector "h1", text: "You"
      assert_no_sideways_scroll
      assert_shot "settings-you-#{width}"
    end
  end

  private
    def assert_no_sideways_scroll
      assert_equal 0, evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
    end

    # Taken as the /setup steps' are (setup_steps_test.rb), then checked: this run's, as wide as the window.
    def assert_shot(name)
      path = Rails.root.join("tmp/screenshots/#{name}.png")
      save_screenshot(path)
      assert path.exist?, "#{path} was not taken"
      assert_operator path.mtime, :>=, @started, "#{path} is from an earlier run"
      assert_equal evaluate_script("Math.round(innerWidth * devicePixelRatio)"), path.binread(24).byteslice(16, 4).unpack1("N"), "#{path} is not the window's width"
    end
end

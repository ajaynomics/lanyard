require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Found on a live install: a self-serve owner was shown what a
# self-serve workspace doesn't have. Her Tools page, the workspace's
# iMessage and Concourse switches, and on Channels the lines saying what isn't
# available. There she sees her number and her email, and her calendar: its account and Add to your phone, which
# her reminders and routines reach her through. Her thread's "needs you" badge
# takes her to its Connect step, not to Tools.
class SelfServeOwnerSettingsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include CaldavTestHelper
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.update!(phone_number: "6475550123")
    @workspace = @agent.workspace
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "an ordinary owner still has her Tools page, the switches and every channel" do
    get agent_path(@agent)
    assert_select "a[href=?]", agent_tools_path(@agent), text: "Tools"
    get agent_tools_path(@agent)
    assert_response :success
    get conversation_path(create_conversation(@agent))
    assert_select "#connectors_button[href=?]", agent_tools_path(@agent)

    get workspace_path(@workspace)
    assert_select "#workspace_asks_every_imessage_send"
    assert_select "#workspace_asks_every_concourse_send"
  end

  test "a self-serve owner has no Tools page and no link to one" do
    @workspace.update!(self_serve: true)
    conversation = create_conversation(@agent)

    get agent_tools_path(@agent)
    assert_response :not_found
    patch agent_tool_path(@agent, "send_email"), params: { on: "0" }
    assert_response :not_found
    assert_not_includes @agent.reload.disabled_tools, "send_email"

    [ agent_path(@agent), agent_channels_path(@agent), conversation_path(conversation), conversation_connectors_path(conversation) ].each do |path|
      get path
      assert_response :success
      assert_select "a[href^=?]", agent_tools_path(@agent), { count: 0 }, path
    end
  end

  test "a self-serve owner's workspace has no iMessage or Concourse switches" do
    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)

    assert_select "#tool_switches", count: 0 # No Tool switches at all
    assert_select "#workspace_asks_every_send_email", count: 0
    assert_select "#tool_switches .ui-row", text: /iMessage|Concourse/i, count: 0
    Tool::Catalog::SELF_SERVE_OFF.each { assert_select "#workspace_disabled_#{it}", count: 0 }
  end

  test "a self-serve owner's Channels show her number, her email, and Add to your phone" do
    @workspace.update!(self_serve: true)
    get agent_channels_path(@agent)

    assert_response :success
    assert_equal [ "Email", "Phone", "Add to your phone" ], css_select(".ui-group__title").map { it.text.strip }
    assert_select "#phone_number", /\(647\) 555-0123/
    assert_no_match(/given by the install/, response.body)
    assert_no_match(/not available in self-serve workspaces/, response.body)
  end

  test "a self-serve owner's Channels keep her calendar's account, and saving it works" do
    install_caldav
    @workspace.update!(self_serve: true)
    get agent_channels_path(@agent)

    assert_select "#calendar_account input[name='agent[caldav_username]']"
    assert_select "#phone_calendar"
    patch agent_calendar_account_path(@agent), params: { agent: { caldav_username: "agent-1", caldav_password: "app-password" } }
    assert_redirected_to agent_channels_path(@agent)
    assert_equal "agent-1", @agent.reload.caldav_username
  ensure
    remove_caldav
  end

  test "a self-serve owner's thread says a connector needs her, and links to its Connect step, not Tools" do
    # Connected before self-serve stopped offering DeepWiki: one connected then keeps working.
    @workspace.mcp_servers.create!(user: @agent.user, name: "deepwiki", url: McpServer::SelfServe::DEEPWIKI, refresh_error: "Could not reach deepwiki: 503.")
    @workspace.update!(self_serve: true)
    conversation = create_conversation(@agent)

    with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }) do
      get conversation_path(conversation)
      assert_select "#connectors_button", count: 0
      assert_select "a[href^=?]", agent_tools_path(@agent), count: 0
      assert_select "#connectors_badge[href=?]", "##{dom_id(conversation, :connect)}", text: /1 needs you/
      assert_select "##{dom_id(conversation, :connect)}"
    end

    # With no Connect step to offer, the badge goes to her connectors.
    with_setting(:connectors, :apps, {}) do
      get conversation_path(conversation)
      assert_select "#connectors_badge[href=?]", workspace_connectors_path(@workspace), text: /1 needs you/
      get workspace_connectors_path(@workspace)
      assert_response :success
    end
  end

  # Rechecked on a live install: her assistant's page, opened from her card on home.
  test "a self-serve owner's assistant page: her drawing, back to Your office, the quiet-phone line and no signature switch" do
    @workspace.update!(self_serve: true)
    @agent.user.update!(username: "owner")
    @agent.update!(name: "Jane")
    with_setting(:app, :paperwork_look, true) { get agent_page_path(@agent) }

    assert_select ".settings__header img[src='/brand/jane-avatar.svg']"
    assert_select ".settings__header .ui-avatar", count: 0
    assert_select "a.settings-nav__out[href=?]", root_path, text: "‹ Your office"
    assert_select "a.settings__up[href=?]", settings_path, text: "Settings"
    assert_select "#agent_notifications", text: /A card waiting on you makes a sound and comes through even when your phone is set to quiet\./
    assert_select "#agent_notifications", text: /watch/i, count: 0
    assert_select "#agent_signature", count: 0
    assert_select "input[name='agent[ai_assistant_signature]']", count: 0
    assert_select "#agent_email_address .agent-email__change", text: /@.+Change/m
  end

  test "an ordinary owner keeps the signature switch and the way back to the agents" do
    get agent_path(@agent)

    assert_select "#agent_signature input[name='agent[ai_assistant_signature]']"
    assert_select "a.settings-nav__out", text: "‹ Agents"
  end
end

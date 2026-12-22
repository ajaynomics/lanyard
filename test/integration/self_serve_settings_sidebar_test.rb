require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's settings sidebar. The way out goes to
# her office; she keeps You, Notifications, Models and Connections, and has
# Your account, her own workspace's page, in place of Workspaces, Helpers and
# Usage. Under Your assistant, her assistant keeps only her page and How to
# reach her; the pages hidden from her are not found. Her Permissions are a
# plain list she reaches from her assistant's page (SelfServePermissionsTest). An ordinary owner's
# sidebar and pages are as they were.
class SelfServeSettingsSidebarTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  HIDDEN = { "Instructions" => :agent_instructions_path, "Skills" => :agent_skills_path, "Commands" => :agent_prompts_path,
    "Routines" => :agent_routines_path, "Models" => :agent_credentials_path,
    "Helpers" => :agent_helpers_path, "Computer" => :agent_computer_path }.freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @workspace = @agent.workspace
    # Each hidden section would show for her: a computer, and a helper she has had.
    @agent.create_computer!(provider: "local", state: "off")
    @agent.conversation.helpers.create!(call_id: "toolu_done", task: "Done already.", state: "done")
  end

  teardown { remove_sidecar_settings }

  test "a self-serve owner's sidebar: Your office, her four places, Your account, and her assistant's page and How to reach her" do
    @workspace.update!(self_serve: true)
    get agent_path(@agent)

    assert_select "a.settings-nav__out[href=?]", root_path, text: "‹ Your office"
    assert_select "a.settings-nav__out", text: "‹ Agents", count: 0
    assert_select ".settings-nav__link .settings-nav__label", text: "Connections"
    assert_select ".settings-nav__link .settings-nav__label", text: "Connectors", count: 0
    assert_select "a.settings-nav__link[href=?]", workspace_path(@workspace), text: "Your account"
    assert_select "a.settings-nav__link[href=?]", workspace_connectors_path(@workspace)
    assert_select "a.settings-nav__link[href=?]", settings_notifications_path
    assert_select "a.settings-nav__link[href=?]", settings_account_path
    [ workspaces_path, workspace_helpers_path(@workspace), workspace_usage_path(@workspace) ].each do |path|
      assert_select "a[href=?]", path, { count: 0 }, path
    end
    assert_select "h2.settings-nav__title", text: "Your assistant"
    assert_select "h2.settings-nav__title", text: "Agents", count: 0
    assert_select ".settings-nav__sections a", count: 1
    assert_select ".settings-nav__sections a[href=?]", agent_channels_path(@agent), text: "How to reach her"
    HIDDEN.each { |label, path| assert_select "a[href=?]", send(path, @agent), { count: 0 }, label }
    assert_select ".settings-nav__help", text: "Need a hand? support@example.com"
  end

  test "a self-serve owner's sidebar does not mark Your account open on her Connections" do
    @workspace.update!(self_serve: true)
    get workspace_connectors_path(@workspace)
    assert_select "a.settings-nav__link[href=?]", workspace_path(@workspace), text: "Your account"
    assert_select "a.settings-nav__link[href=?][aria-current]", workspace_path(@workspace), count: 0
    assert_select "a.settings-nav__link[href=?][aria-current=page]", workspace_connectors_path(@workspace)
  end

  test "a self-serve owner's assistant's hidden pages are not found" do
    @workspace.update!(self_serve: true)
    HIDDEN.each do |label, path|
      get send(path, @agent)
      assert_response :not_found, label
    end
    get agent_instruction_revisions_path(@agent)
    assert_response :not_found
    patch agent_instructions_path(@agent), params: { agent: { instructions: "Changed" } }
    assert_response :not_found
    assert_not_equal "Changed", @agent.reload.instructions
    patch agent_computer_path(@agent), params: { computer: { state: "on" } }
    assert_response :not_found
    assert_not @agent.reload.computer.on?
    get agent_helpers_panel_path(@agent, format: :turbo_stream)
    assert_response :not_found
  end

  test "a self-serve owner's conversation links to none of her assistant's hidden pages; an ordinary owner's still does" do
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    conversation = create_conversation(@agent)
    conversation.helpers.create!(call_id: "toolu_running", task: "Look.")

    get conversation_path(conversation)
    assert_select "#help_dialog a[href=?]", agent_skills_path(conversation.agent)
    assert_select "#help_dialog a[href=?]", agent_prompts_path(conversation.agent)
    assert_select "a.status-line__helpers[href=?]", agent_helpers_path(conversation.agent), text: "1 helper working"

    @workspace.update!(self_serve: true)
    get conversation_path(conversation)
    assert_response :success
    HIDDEN.each { |label, path| assert_select "a[href^=?]", send(path, conversation.agent), { count: 0 }, label }
    assert_select ".status-line__helpers", text: "1 helper working"
  end

  test "a self-serve owner's workspace Helpers are not found, and her conversations' menu does not offer them" do
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    conversation = create_conversation(@agent)
    get conversation_path(conversation)
    assert_select "a[href=?]", workspace_helpers_path(@workspace), text: "Helpers"

    @workspace.update!(self_serve: true)
    get workspace_helpers_path(@workspace)
    assert_response :not_found
    get workspace_helpers_panel_path(@workspace, format: :turbo_stream)
    assert_response :not_found
    get conversation_path(conversation)
    assert_response :success
    assert_select "a[href=?]", workspace_helpers_path(@workspace), count: 0
  end

  test "a self-serve owner's /settings with nothing picked says Pick a setting on the left, beside the list" do
    @workspace.update!(self_serve: true)
    get settings_path

    assert_select ".settings[data-index=true]"
    assert_select ".settings__pane .settings__empty", text: "Pick a setting on the left."
    assert_select ".settings__nav a.settings-nav__link[href=?]", workspace_path(@workspace), text: "Your account"
    assert_select ".settings__nav a.settings-nav__link[href=?]", agent_page_path(@agent)
    assert_select "a.settings__up[href=?]", root_path, text: "Your office"
  end

  test "a self-serve owner's Settings for the phone app list the same places" do
    @workspace.update!(self_serve: true)
    get settings_path(format: :json)

    titles = response.parsed_body["sections"].map { it["title"] }
    names = response.parsed_body["sections"].flat_map { it["places"] }.map { it["name"] }
    assert_includes titles, "Your assistant"
    assert_not_includes titles, "Agents"
    assert_includes names, "Connections"
    assert_includes names, "Your account"
    assert_empty names & %w[ Workspaces Helpers Usage Connectors ]
  end

  test "an ordinary owner's sidebar, /settings and her agent's pages are as they were" do
    get agent_path(@agent)

    assert_select "a.settings-nav__out", text: "‹ Agents"
    assert_select "a.settings-nav__link[href=?]", workspaces_path, text: "Workspaces"
    assert_select "a.settings-nav__link[href=?]", workspace_connectors_path(@workspace), text: "Connections"
    assert_select "a.settings-nav__link[href=?]", workspace_helpers_path(@workspace), text: "Helpers"
    assert_select "a.settings-nav__link[href=?]", workspace_usage_path(@workspace), text: "Usage"
    assert_select "a.settings-nav__link", text: "Your account", count: 0
    assert_select "h2.settings-nav__title", text: "Agents"
    assert_select ".settings-nav__sections a[href=?]", agent_channels_path(@agent), text: "Channels"
    HIDDEN.each do |label, path|
      assert_select ".settings-nav__sections a[href=?]", send(path, @agent), { text: label }, label
      get send(path, @agent)
      assert_response :success, label
      get agent_path(@agent)
    end

    get workspace_helpers_path(@workspace)
    assert_response :success

    get settings_path
    assert_select ".settings__empty", text: "Choose a setting."
    assert_select "a.settings__up[href=?]", conversations_path, text: "Your office"
    get settings_path(format: :json)
    assert_includes response.parsed_body["sections"].map { it["title"] }, "Agents"
  end
end

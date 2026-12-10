require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Someone new meets their agent: in its empty thread the agent speaks first,
# by name, with three things to try under its words, and their own workspace
# can be renamed from its menu beside the thread.
class FirstRunTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "the agent speaks first in its empty thread, with three starters, each sent as is" do
    get conversation_path(@conversation)
    assert_response :success

    assert_select ".chat__empty .ui-message[data-role=assistant][data-align=start]" do
      assert_select ".ui-bubble", text: /\AHi, I'm #{@agent.name}\./
    end
    starters = css_select(".chat__empty form .chat__suggestion")
    assert_equal 3, starters.size
    starters.each do |starter|
      form = starter.ancestors("form").first
      assert_equal conversation_submissions_path(@conversation), form["action"]
      assert_equal starter.text.strip, form.at_css("input[name=content]")["value"]
    end
  end

  test "an install may give the agent's greeting and its starters, and leave out the commands line" do
    get conversation_path(@conversation)
    assert_select ".chat__empty kbd", text: "/"

    with_setting(:app, :greeting, "Hi, I'm {{name}}. I start today.") do
      with_setting(:app, :suggestions, [ "Take notes on how my business works.", "Draft a nudge to a late payer." ]) do
        with_setting(:app, :commands_hint, false) do
          get conversation_path(@conversation)
        end
      end
    end

    assert_select ".chat__empty .ui-bubble", text: "Hi, I'm #{@agent.name}. I start today."
    assert_equal [ "Take notes on how my business works.", "Draft a nudge to a late payer." ],
      css_select(".chat__empty .chat__suggestion").map { it.text.strip }
    assert_select ".chat__empty kbd", count: 0
  end

  test "their own workspace has Rename in its menu beside the thread, and a member of a shared one sees none" do
    get conversation_path(@conversation)
    personal = @user.personal_workspace
    assert_select "#menu_workspace_#{personal.id} a[href=?]", edit_workspace_path(personal), text: "Rename"

    shared = Workspace.create!(name: "Acorn")
    shared.memberships.create!(user: create_user(name: "Olive"), role: "owner")
    shared.memberships.create!(user: @user, role: "member")
    get conversation_path(@conversation)
    assert_select "#menu_workspace_#{shared.id}"
    assert_select "#menu_workspace_#{shared.id} a", text: "Rename", count: 0
  end
end

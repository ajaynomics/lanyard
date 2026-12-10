require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Found on a live install: a self-serve owner's workspace page showed what
# she can't use (who pays, the colour, agent setups, the install's inheritance)
# and the install's words. She keeps its name, its approvals and its tool
# switches, in her words; any other workspace's page is as it was.
class SelfServeWorkspacePageTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: test reads the person it signed in
  end
  teardown { remove_sidecar_settings }

  test "a self-serve owner sees its name, approvals and tool switches, and not who pays, its colour, agent setups or inheritance" do
    @workspace.update!(self_serve: true, name: "Bakery")
    get workspace_path(@workspace)

    assert_response :success
    assert_select "#brand", count: 0 # her business name is the workspace's, changed at Change name
    assert_select "#approval_policy select[name='workspace[approval_policy]']"
    assert_select "#tool_switches", count: 0 # No Tool switches for her

    assert_select "#payer", count: 0
    assert_no_match(/Billed to|Whose model account pays/, response.body)
    assert_select "#export .ui-group__help", text: "A zip of her instructions, her conversations, her notes, her documents and her own calendar. " \
      "Pictures and files sent in conversations aren’t included. The download link works for 24 hours."
    assert_select "a[href=?]", workspace_agent_setups_path(@workspace), count: 0
    assert_no_match(/With inheritance/, response.body)
  end

  test "a self-serve owner's approvals and tool switches are in the approved words" do
    @workspace.update!(self_serve: true, name: "Bakery")
    get workspace_path(@workspace)

    assert_select "#approval_policy option[value='']", text: "Ask before anything (standard)"
    assert_select "#approval_policy option", text: /Install's default/, count: 0
    # The self-serve design replaced her approvals help (SelfServeAccountTest).
    assert_select "#approval_policy .ui-group__help", text: /Payments and sign-ins always ask, and every step is kept in her conversation\./
    assert_select "#approval_policy .ui-group__help", text: /saved API key/, count: 0
    assert_no_match(/These switches apply/, response.body)
  end

  test "any other workspace's page is as it was" do
    get workspace_path(@workspace)

    assert_select "#payer"
    assert_select "#brand select[name='workspace[accent_hue]']"
    assert_select "#brand .ui-group__help", text: /Blank is the install’s\./
    assert_select "#export .ui-group__help", text: /A zip of each assistant’s threads/
    assert_select "a[href=?]", workspace_agent_setups_path(@workspace), text: "Agent setups"
    assert_match(/With inheritance: /, response.body)
    assert_select "#approval_policy .ui-group__help", text: /as does the first call with each saved API key/
    assert_select "#tool_switches .ui-group__help", text: /An agent can add restrictions but cannot undo these\./
  end
end

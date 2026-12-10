require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's workspace page is "Your account". Its
# heading is her business's name, without the line about her own workspace;
# Rename is Change name; the approvals row is "Before she acts", in her words;
# and there is no turning tools off. What her page hides (who pays, the colour,
# agent setups, turning tools off) is refused for her too. Any other owner's
# page, and what it offers, is as it was.
class SelfServeAccountTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: test reads the person it signed in
    @workspace.update!(name: "Bakery")
  end
  teardown { remove_sidecar_settings }

  test "a self-serve owner's page is headed by her business's name, with Change name and no own-workspace line" do
    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)

    assert_select "h1", text: "Bakery"
    assert_select ".page__actions a[href=?]", edit_workspace_path(@workspace), text: "Change name"
    assert_select "a", text: "Rename", count: 0
    assert_no_match(/Your own workspace/, response.body)

    get edit_workspace_path(@workspace)
    assert_select "h1", text: "Change name"
    assert_select "title", text: /Change name/
    assert_no_match(/Rename/, response.body)
  end

  test "a self-serve owner's approvals row is Before she acts, in the approved words" do
    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)

    assert_select "#approval_policy label", text: "Before she actsWhat she checks with you first."
    assert_select "#approval_policy label .ui-row__detail", text: "What she checks with you first."
    assert_select "#approval_policy option[value='']", text: "Ask before anything (standard)"
    assert_select "#approval_policy option[value='others']", text: "Ask before anything that reaches other people"
    assert_select "#approval_policy option", count: 2
    assert_select "#approval_policy .ui-group__help", text: "Ask before anything: she checks with you before she changes anything outside #{Brand.install.name}. Ask before anything that reaches other people: she drafts and books on her own, and checks with you before anything goes to someone else. Either way, once you tap “Always” for someone, her mail to them goes without asking. Payments and sign-ins always ask, and every step is kept in her conversation."
    assert_select "#approval_policy", text: /Its agents|Each agent’s Permissions|recorded in its thread/, count: 0
  end

  test "a self-serve owner can't turn tools off for her workspace" do
    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)

    assert_select "#tool_switches", count: 0
    assert_select "#workspace_disabled_tools", count: 0
    assert_no_match(/Turn tools off for this workspace/, response.body)

    patch workspace_tool_switches_path(@workspace), params: { tool: "send_email", setting: "disabled_tools", on: "1" }
    assert_response :not_found
    assert_empty @workspace.reload.disabled_tools

    patch workspace_tool_switches_path(@workspace), params: { tool: "send_email", setting: "asks_every", on: "1" }
    assert_response :not_found
    assert_empty @workspace.reload.asks_every
  end

  test "a self-serve owner can't choose who pays, a colour or agent setups" do
    @workspace.update!(self_serve: true)

    patch workspace_payer_path(@workspace), params: { workspace: { payer_id: @workspace.id } }
    assert_response :not_found
    assert_nil @workspace.reload.payer_id

    patch workspace_brand_path(@workspace), params: { workspace: { app_name: "Bakery", accent_hue: "150" } }
    assert_response :not_found
    assert_nil @workspace.reload.accent_hue
    patch workspace_brand_path(@workspace), params: { workspace: { app_name: "Corner Bakery" } }
    assert_response :not_found
    assert_nil @workspace.reload.app_name

    get workspace_agent_setups_path(@workspace)
    assert_response :not_found
    get new_workspace_agent_setup_path(@workspace)
    assert_response :not_found
  end

  test "any other owner's page is as it was" do
    get workspace_path(@workspace)

    assert_select ".page__actions a[href=?]", edit_workspace_path(@workspace), text: "Rename"
    get edit_workspace_path(@workspace)
    assert_select "h1", text: "Rename Bakery"
    get workspace_path(@workspace)
    assert_select "p", text: "Your own workspace: its agents, threads and connectors are yours alone."
    assert_select "#approval_policy label", text: "Its agentsWhat they ask you before doing."
    assert_select "#approval_policy option[value='others']", text: "Ask before what reaches other people"
    assert_select "#approval_policy .ui-group__help", text: /Each agent’s Permissions lists what else it asks\.\s+Each call is recorded in its thread\./
    assert_select "#workspace_disabled_tools summary", text: "Turn tools off for this workspace"

    patch workspace_tool_switches_path(@workspace), params: { tool: "send_email", setting: "disabled_tools", on: "1" }
    assert_includes @workspace.reload.disabled_tools, "send_email"
    patch workspace_brand_path(@workspace), params: { workspace: { app_name: "Bakery", accent_hue: "150" } }
    assert_equal 150, @workspace.reload.accent_hue
    get workspace_agent_setups_path(@workspace)
    assert_response :success
  end

  test "a self-serve owner's own-instruction approval is Her instructions, in the approved words" do
    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)

    assert_select "#instruction_change_permissions_title", text: "Her instructions"
    assert_select "#instruction_change_permissions label", text: "Ask before she changes her own instructions"
    assert_select "#instruction_change_permissions option", count: 3
    assert_select "#instruction_change_permissions option[value='']", text: "Use default"
    assert_select "#instruction_change_permissions option[value='1']", text: "Ask"
    assert_select "#instruction_change_permissions option[value='0']", text: "Don’t ask"
    assert_select "#instruction_change_permissions .ui-group__help", text: "She asks you first."
    assert_no_match(/Own-instruction approval|Approval required|shared instructions|With inheritance/, response.body)

    @workspace.update!(own_instruction_approval: false)
    get workspace_path(@workspace)
    assert_select "#instruction_change_permissions .ui-group__help", text: "She changes them without asking."

    with_setting(:access, :admins, []) do
      get workspace_path(@workspace)
      assert_select "#instruction_change_permissions p.ui-row__label", text: "Ask before she changes her own instructions"
    end
  end

  test "a self-serve owner's name hint is the approved one" do
    @workspace.update!(self_serve: true)
    get edit_workspace_path(@workspace)

    assert_select ".field__hint", text: "Your business name. Leave it blank to use your own name."
    assert_no_match(/Your own workspace/, response.body)
  end

  test "a self-serve owner's approvals notice says what she chose, in the approved words" do
    @workspace.update!(self_serve: true)

    patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "" } }
    assert_equal "Saved. Before she acts: Ask before anything.", flash[:notice]
    patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "others" } }
    assert_equal "Saved. Before she acts: Ask before anything that reaches other people.", flash[:notice]
  end

  test "any other owner's own-instruction approval, name hint and approvals notice are as they were" do
    get workspace_path(@workspace)
    assert_select "#instruction_change_permissions_title", text: "Own-instruction approval"
    assert_select "#instruction_change_permissions label", text: "Ask before agents change their own instructions"
    assert_select "#instruction_change_permissions option[value='']", text: "Inherit from install"
    assert_select "#instruction_change_permissions option[value='0']", text: "Don’t ask"
    assert_select "#instruction_change_permissions .ui-group__help", text: /\AApproval required\.\s+Changes to shared instructions still need the workspace owner’s approval\.\s+With inheritance: ask\.\z/

    get edit_workspace_path(@workspace)
    assert_select ".field__hint", text: "Your own workspace. Left blank, it goes by your name."

    patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "others" } }
    assert_equal "Bakery: ask before what reaches other people.", flash[:notice]
  end
end

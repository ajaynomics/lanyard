require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class WorkspaceKongGatewayTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent(name: "Olive")
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in user
    @personal = @owner.personal_workspace

    @shared = Workspace.create!(name: "Team")
    @shared.memberships.create!(user: @owner, role: "owner")

    @other = create_user(name: "Bob")
    @member_workspace = Workspace.create!(name: "BobsTeam")
    @member_workspace.memberships.create!(user: @other, role: "owner")
    @member_workspace.memberships.create!(user: @owner, role: "member")
  end

  teardown { remove_sidecar_settings }

  test "owner configures, updates URL without re-pasting key, and removes Kong credentials on personal workspace" do
    get workspace_path(@personal)
    assert_response :ok
    assert_select "#kong_gateway input[name='workspace[kong_base_url]']"

    patch workspace_kong_gateway_path(@personal), params: {
      workspace: { kong_base_url: "https://olive.kong.example.com/bedrock/v1/", kong_virtual_key: "vk-olive-secret-7788" }
    }
    assert_redirected_to workspace_path(@personal)
    follow_redirect!
    assert_response :ok
    assert_includes response.body, "https://olive.kong.example.com/bedrock"
    assert_includes response.body, "7788"
    assert_not_includes response.body, "vk-olive-secret-7788"

    patch workspace_kong_gateway_path(@personal), params: {
      workspace: { kong_base_url: "https://olive-v2.kong.example.com/bedrock", kong_virtual_key: "" }
    }
    assert_redirected_to workspace_path(@personal)
    assert_equal "https://olive-v2.kong.example.com/bedrock", @personal.reload.kong_base_url
    assert_equal "vk-olive-secret-7788", @personal.kong_virtual_key

    delete workspace_kong_gateway_path(@personal)
    assert_redirected_to workspace_path(@personal)
    assert_not @personal.reload.kong_gateway_configured?
  end

  test "shared workspace owner can configure Kong credentials" do
    patch workspace_kong_gateway_path(@shared), params: {
      workspace: { kong_base_url: "https://team.kong.example.com/bedrock", kong_virtual_key: "vk-team-key-1234" }
    }
    assert_redirected_to workspace_path(@shared)
    assert_equal "https://team.kong.example.com/bedrock", @shared.reload.kong_base_url
    assert_equal "vk-team-key-1234", @shared.kong_virtual_key
  end

  test "non-owner member and outsiders cannot modify or remove another workspace's Kong credentials" do
    @member_workspace.update!(kong_base_url: "https://bob.kong.example.com/bedrock", kong_virtual_key: "vk-bob-secret-4321")

    get workspace_path(@member_workspace)
    assert_response :ok
    assert_select "#kong_gateway form", count: 0
    assert_not_includes response.body, "vk-bob-secret-4321"

    patch workspace_kong_gateway_path(@member_workspace), params: {
      workspace: { kong_base_url: "https://evil.example.com/bedrock", kong_virtual_key: "vk-evil" }
    }
    assert_response :not_found
    assert_equal "https://bob.kong.example.com/bedrock", @member_workspace.reload.kong_base_url

    delete workspace_kong_gateway_path(@member_workspace)
    assert_response :not_found
    assert @member_workspace.reload.kong_gateway_configured?

    patch workspace_kong_gateway_path(@other.personal_workspace), params: {
      workspace: { kong_base_url: "https://evil.example.com/bedrock", kong_virtual_key: "vk-evil" }
    }
    assert_response :not_found
  end
end

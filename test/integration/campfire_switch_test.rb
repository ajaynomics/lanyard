require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Campfire is off unless the install switches it on (APP__CAMPFIRE), as the
# test environment does (config/app.yml). Off, it is gone everywhere at once:
# the workspace's section, the agent's channel, its tools and every Campfire
# page, which are not found, as if the install had no Campfire at all.
class CampfireSwitchTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CAMPFIRE = "http://example-campfire".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent(name: "Owner")
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @workspace = Workspace.create!(name: "Pilot")
    @workspace.memberships.create!(user: @owner, role: "owner")
    @agent = @workspace.agents.create!(user: @owner, name: "Iris", instructions: "Help.", model: Agent.models.first)
    @bot = @agent.create_campfire_bot!(bot_key: "4-abc123")
    get workspace_path(@workspace)
  end

  teardown { remove_sidecar_settings }

  test "on, Campfire shows on the workspace and the agent's channels, and the agent has its tools" do
    with_setting(:campfire, :url, CAMPFIRE) do
      get workspace_path(@workspace)
      assert_select "#campfire input[name='workspace[campfire_url]']"
      get agent_channels_path(@agent)
      assert_select "#campfire", text: /Campfire/
      get agent_permissions_path(@agent)
      assert_match "Campfire is unchanged.", response.body
      assert_includes @agent.reload.own_tools.map(&:tool_name), "campfire_say"

      patch workspace_campfire_path(@workspace), params: { workspace: { campfire_url: CAMPFIRE } }
      assert_redirected_to workspace_path(@workspace)
      post campfire_webhook_path(@bot.token), params: { room: { id: 3 }, user: { id: 2 }, message: { id: 41 } }, as: :json
      assert_response :no_content
    end
  end

  test "off, Campfire shows nowhere, the agent has none of its tools, and its pages are not found" do
    with_setting(:campfire, :url, CAMPFIRE) do
      with_setting(:app, :campfire, false) do
        @workspace.update!(campfire_url: "https://chat.pilot.example.com")

        get workspace_path(@workspace)
        assert_response :success
        assert_select "#campfire", count: 0
        get agent_channels_path(@agent)
        assert_response :success
        assert_select "#campfire", count: 0
        get agent_permissions_path(@agent)
        assert_no_match "Campfire", response.body
        assert_empty @agent.reload.own_tools.map(&:tool_name).grep(/campfire/)
        assert_not @agent.campfire.configured?, "not the workspace's own Campfire either"

        patch workspace_campfire_path(@workspace), params: { workspace: { campfire_url: CAMPFIRE } }
        assert_response :not_found
        delete workspace_campfire_path(@workspace)
        assert_response :not_found
        post agent_campfire_bot_path(@agent)
        assert_response :not_found
        patch agent_campfire_bot_path(@agent), params: { campfire_bot: { bot_key: "5-def456" } }
        assert_response :not_found
        post agent_campfire_bot_token_path(@agent)
        assert_response :not_found
        delete agent_campfire_bot_path(@agent)
        assert_response :not_found
        post campfire_webhook_path(@bot.token), params: { room: { id: 3 }, user: { id: 2 }, message: { id: 41 } }, as: :json
        assert_response :not_found

        assert_equal "https://chat.pilot.example.com", @workspace.reload.campfire_url
        assert_equal "4-abc123", @bot.reload.bot_key, "nothing is removed: switched on again, it is as it was"
      end
    end
  end
end

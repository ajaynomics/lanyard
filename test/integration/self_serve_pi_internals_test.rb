require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner never meets pi's own machinery: no "Paste from pi" on the
# workspace's connectors, no prompt-cache banner on an agent's channels. An
# install admin, or anyone in an ordinary workspace, still sees both.
class SelfServePiInternalsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @user.personal_workspace
    @agent = @workspace.agents.sole
    @agent.conversation.messages.create!(entry_key: "r1", entry_id: 1, role: "assistant", content: "Reply",
      usage: { "input" => 3, "cacheRead" => 0, "cacheWrite" => 60_000, "output" => 10, "totalTokens" => 60_013, "model" => "anthropic/claude-opus-5-5" })
  end
  teardown { remove_sidecar_settings }

  # The test install's admins name operator@example.com, the person signed in;
  # the owner who is not an admin is the same person, with that list emptied.

  test "a self-serve owner sees neither Paste from pi nor the prompt-cache banner" do
    @workspace.update!(self_serve: true)

    with_setting(:access, :admins, []) { assert_pi_internals shown: false }
  end

  test "an ordinary workspace's owner sees both" do
    with_setting(:access, :admins, []) { assert_pi_internals shown: true }
  end

  test "an install admin sees both, in a self-serve workspace too" do
    @workspace.update!(self_serve: true)

    with_setting(:access, :admins, %w[ operator@example.com ]) { assert_pi_internals shown: true }
  end

  private
    def assert_pi_internals(shown:)
      count = shown ? 1 : 0

      get workspace_connectors_path(@workspace)
      assert_response :success
      assert_select "#paste_from_pi", count: count
      assert_select "#pasted_connector", count: count

      get agent_channels_path(@agent)
      assert_response :success
      assert_select ".settings__cache", count: count
    end
end

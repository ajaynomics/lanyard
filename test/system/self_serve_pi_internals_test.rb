require "application_system_test_case"

# A self-serve owner never meets pi's own machinery: no "Paste from pi" on the
# workspace's connectors, no prompt-cache banner on an agent's channels. An
# install admin still sees both, at a phone's width and a laptop's.
class SelfServePiInternalsSystemTest < ApplicationSystemTestCase
  setup do
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @workspace = @user.personal_workspace
    @workspace.update!(self_serve: true)
    @agent = @workspace.agents.sole
    @agent.conversation.messages.create!(entry_key: "r1", entry_id: 1, role: "assistant", content: "Reply",
      usage: { "input" => 3, "cacheRead" => 0, "cacheWrite" => 60_000, "output" => 10, "totalTokens" => 60_013, "model" => "anthropic/claude-opus-5-5" })
  end

  test "a self-serve owner sees neither Paste from pi nor the prompt-cache banner; an install admin sees both" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)

      with_setting(:access, :admins, []) do
        visit workspace_connectors_path(@workspace)
        assert_selector "h1", text: "Connections" # a self-serve owner's name for them
        assert_no_selector "#paste_from_pi"

        visit agent_channels_path(@agent)
        assert_selector "h1", text: "How to reach her" # a self-serve owner's Channels
        assert_no_selector ".settings__cache"
      end

      with_setting(:access, :admins, [ "operator@example.com" ]) do
        visit workspace_connectors_path(@workspace)
        assert_selector "#paste_from_pi", text: /paste from pi/i

        visit agent_channels_path(@agent)
        assert_selector ".settings__cache", text: /prompt cache is warm/i
      end
    end
  end
end

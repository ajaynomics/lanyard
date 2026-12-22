require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Rendering a failed conversation row in the Agents list or chat sidebar calls
# Conversation::Failure.models_link -> Agent#thinking_credential_for, which reads
# workspace.owner (and owner.personal_workspace when taken_at is set).
# Workspace::Group loads threads with strict_loading, so those associations must
# be preloaded rather than raising StrictLoadingViolationError (#2604/#2605).
class WorkspaceGroupStrictLoadingTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @workspace = @user.personal_workspace
    @current = @user.agents.sole.conversation
    @failed_agent = @user.start_agent("Scout", workspace: @workspace)
    @failed_agent.update_columns(model: "anthropic/claude-opus-5-5")
    @failed = @failed_agent.conversation
    @failed.update!(status: "error", failure: "own_credential_rejected")
  end

  teardown { remove_sidecar_settings }

  test "conversations#show sidebar renders a failed thread without StrictLoadingViolationError" do
    get conversation_path(@current)

    assert_response :success
    assert_select ".chat-sidebar #row_conversation_#{@failed.id}[data-standing=error]", count: 1
  end

  test "conversations#index renders a failed thread without StrictLoadingViolationError" do
    get conversations_path(lens: "list")

    assert_response :success
    assert_select "#conversations #row_conversation_#{@failed.id}[data-standing=error]", count: 1
  end

  test "conversations#show sidebar renders a failed taken agent without StrictLoadingViolationError" do
    @failed_agent.update!(taken_at: 1.hour.ago)
    @failed.update!(status: "error", failure: Conversation::Failure::TAKEN_PLAN_NEEDED)

    get conversation_path(@current)

    assert_response :success
    assert_select ".chat-sidebar #row_conversation_#{@failed.id}[data-standing=error]", count: 1
  end

  test "Workspace::Group#threads fallback preloads workspace owner for Conversation::Failure.text" do
    group = Workspace::Group.new(@workspace, { lens: "list" }, waiting: [])
    failed = group.conversations.find { it.id == @failed.id }

    assert_kind_of String, Conversation::Failure.text("own_credential_rejected", failed)
  end
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Make it mine, assign controller: Agents::AssignmentsController
# (create, destroy) is the owner's alone.
class AgentAssignmentTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @alice, @bob, @carol = %w[ Alice Bob Carol ].map { create_user(name: it) }
    @alice.personal_workspace.update!(self_serve: true)
    @desk = @alice.start_agent("Desk", defer_setup_jobs: true)
  end
  teardown { remove_sidecar_settings }

  test "owner assigns and unassigns over HTTP; Bob reads and writes its thread; non-owners get 404" do
    sign_in_as @bob
    post agent_assignment_path(@desk), params: { assignment: { email: @bob.email } }
    assert_response :not_found

    sign_in_as @alice
    post agent_assignment_path(@desk), params: { assignment: { email: "nobody@example.test" } }
    assert_match "nobody@example.test", flash[:alert]
    post agent_assignment_path(@desk), params: { assignment: { email: @alice.email } }
    assert_match "Desk is yours already", flash[:alert]

    post agent_assignment_path(@desk), params: { assignment: { email: "Bob@example.com " } }
    assert_equal @bob, @desk.reload.assignee

    conversation = create_conversation(@desk)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .with { JSON.parse(it.body)["author"] == { "userId" => @bob.id.to_s } }.to_return(status: 202, body: { id: 1 }.to_json)
    sign_in_as @bob
    get conversation_path(conversation)
    assert_response :ok
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-1" }
    assert_requested sent

    post agent_assignment_path(@desk), params: { assignment: { email: @carol.email } }
    assert_response :not_found
    delete agent_assignment_path(@desk)
    assert_response :not_found
    assert_equal @bob, @desk.reload.assignee

    assert_no_difference(-> { Workspace.count }) { post workspaces_path, params: { workspace: { name: "Another" } } }
    assert_no_difference(-> { Workspace::Invitation.count + Workspace::Membership.count }) do
      post workspace_invitations_path(@desk.workspace), params: { invitation: { email: @carol.email } }
    end

    sign_in_as @alice
    delete agent_assignment_path(@desk)
    assert_nil @desk.reload.assignee
    sign_in_as @bob
    get agent_page_path(@desk)
    assert_response :not_found
  end

  test "assign screen shows the exact notice to the giver once assigned, and hides controls from non-owners" do
    sign_in_as @alice
    get agent_page_path(@desk)
    assert_response :ok
    assert_select "#agent_assignment form[action='#{agent_assignment_path(@desk)}']", count: 1
    assert_select "#agent_assignment .ui-group__help", count: 0

    assert @desk.assign_to(@bob.email, by: @alice)
    get agent_page_path(@desk)
    assert_response :ok
    assert_select "#agent_assignment .ui-group__help",
      text: "Until Bob makes Desk theirs, they can use your connections in its conversations (except Gmail), its mailboxes and calendars, and any site you’re signed in to on its computer, as you. Your saved passwords and keys still need your yes each time."

    sign_in_as @bob
    get agent_page_path(@desk)
    assert_response :ok
    assert_select "#agent_assignment", count: 0
  end

  private
    def sign_in_as(user) = sign_in_via_ajent(subject: user.oidc_sub, email: user.email, name: user.name)
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An assistant's thread is at its person's username and its handle, /maya/ada (config/routes.rb); its old address, by
# its id, sends there for good. Its settings stay at /maya/agents/ada, and a branch or helper at its own id.
class ThreadAddressTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.user.update!(username: "maya")
    @thread = @agent.conversation
  end
  teardown { remove_sidecar_settings }

  test "the thread opens at its person's username and its handle" do
    get "/maya/#{@agent.handle}"

    assert_response :success
    assert_select "[data-conversation-id=?]", @thread.id.to_s
  end

  test "the thread's old address sends there for good, keeping what it asked" do
    get "/conversations/#{@thread.id}"
    assert_response :moved_permanently
    assert_redirected_to "/maya/#{@agent.handle}"

    get "/conversations/#{@thread.id}?share=7"
    assert_redirected_to "/maya/#{@agent.handle}?share=7"
  end

  test "a username the person has left sends to the one they have now" do
    @agent.user.update!(username: "maya-k")

    get "/maya/#{@agent.handle}"
    assert_response :moved_permanently
    assert_redirected_to "/maya-k/#{@agent.handle}"
  end

  test "the assistant's settings stay at /username/agents/handle" do
    get "/maya/agents/#{@agent.handle}"
    assert_response :success
    assert_select "title", /Settings/
  end

  test "a branch stays at its own id" do
    branch = @agent.conversations.create!(parent: @thread, root: @thread, request_id: "branch", durable_id: "12")

    get "/conversations/#{branch.id}"
    assert_response :success
  end

  test "before its person has a username, the thread stays at its id" do
    @agent.user.update_columns(username: nil)

    get "/conversations/#{@thread.id}"
    assert_response :success
  end

  test "a thread at another person's username, or one outside the person's workspaces, is not found" do
    other = User.create!(oidc_sub: "other", email: "jo@elsewhere.test", username: "jo") # tenancy-ok: another person, for the test
    theirs = other.start_agent("Robin")

    get "/jo/#{theirs.handle}"
    assert_response :not_found
    get "/sam/#{@agent.handle}"
    assert_response :not_found
    get "/maya/nobody"
    assert_response :not_found
    get "/conversations/#{theirs.conversation.id}"
    assert_response :not_found
    assert_nil response.location
  end
end

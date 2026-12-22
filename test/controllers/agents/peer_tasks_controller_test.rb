require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/concourse_test_helper"

class Agents::PeerTasksControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ConcourseTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @conversation = create_conversation(@agent)
  end
  teardown { remove_sidecar_settings }

  test "the agent's open sent tasks split by waiting on peer, needs answer, and unread replies; settled ones are gone" do
    create_concourse_agent(@agent)
    branch = @agent.conversations.create!(request_id: "b-1", parent: @conversation, root: @conversation, title: "Lee's notes", durable_id: "13")
    branch.peer_tasks.create!(task_id: "a1b2c3d4-0000", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_INPUT_REQUIRED")
    unread_branch = @agent.conversations.create!(request_id: "b-2", parent: @conversation, root: @conversation, title: "Pat's reply", durable_id: "14")
    unread_branch.peer_tasks.create!(task_id: "c9d0e1f2-0000", peer: "acme/pat", direction: "outbound", state: "TASK_STATE_WORKING",
      delivered_ids: [ "m-1" ])
    @conversation.peer_tasks.create!(task_id: "f3e4d5c6-0000", peer: "acme/kai", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    @conversation.peer_tasks.create!(task_id: "e5f6a7b8-0000", peer: "acme/robin", direction: "inbound", state: "TASK_STATE_WORKING")
    @conversation.peer_tasks.create!(task_id: "done-0000", peer: "acme/sam", direction: "outbound", state: "TASK_STATE_COMPLETED")

    get agent_peer_tasks_path(@agent)

    assert_select "a[aria-current=page]", text: "Concourse tasks"
    assert_select "#needs_answer_tasks", text: "Asked a question"
    assert_select "#needs_answer_tasks + .ui-group__rows .ui-row", count: 1, text: /To acme\/lee.*Asks a question · sent less than a minute ago.*Task a1b2c3d4/m do
      assert_select "a[href=?]", conversation_path(branch), text: "Open earlier conversation"
    end
    assert_select "#unread_replies_tasks", text: "New replies"
    assert_select "#unread_replies_tasks + .ui-group__rows .ui-row", count: 1, text: /To acme\/pat.*Working.*Task c9d0e1f2/m do
      assert_select "a[href=?]", conversation_path(unread_branch), text: "Open earlier conversation"
    end
    assert_select "#waiting_on_peer_tasks", text: "Waiting on others"
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", count: 1, text: /To acme\/kai.*Sent.*Task f3e4d5c6/m do
      assert_select "a[href=?]", conversation_path(@conversation), text: "Open conversation"
    end
    assert_select "#inbound_tasks", text: "Sent to #{@agent.name}"
    assert_select "#inbound_tasks + .ui-group__rows .ui-row", count: 1, text: /From acme\/robin.*Working/m do
      assert_select "a[href=?]", conversation_path(@conversation), text: "Open conversation"
    end
    assert_select ".ui-group__help", text: /Tasks leave this list once they’re completed, failed, rejected or cancelled\. #{@agent.name} settles them\./
    assert_select ".ui-row", text: /acme\/sam/, count: 0

    travel_to(1.minute.from_now) { unread_branch.read! }
    get agent_peer_tasks_path(@agent)
    assert_select "#unread_replies_tasks", count: 0
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", count: 2
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", text: /To acme\/pat/
  end

  test "each task's network shows once the agent has more than one, and selecting an identity filters open tasks" do
    primary = create_concourse_agent(@agent)
    @conversation.peer_tasks.create!(task_id: "a1b2c3d4-0000", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_WORKING")
    get agent_peer_tasks_path(@agent)
    assert_select ".ui-row", text: /on acme/, count: 0

    second = create_second_network(@agent)
    @conversation.peer_tasks.create!(task_id: "e5f6a7b8-0000", peer: "example/robin", direction: "inbound", state: "TASK_STATE_WORKING", concourse_agent: second)
    get agent_peer_tasks_path(@agent)
    assert_select "nav[aria-label='Concourse addresses'] a", text: "All addresses"
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", text: /Task a1b2c3d4 · on acme/
    assert_select "#inbound_tasks + .ui-group__rows .ui-row", text: /Task e5f6a7b8 · on example/

    get agent_peer_tasks_path(@agent, identity: primary.id)
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", count: 1, text: /To acme\/lee/
    assert_select "#inbound_tasks", count: 0

    get agent_peer_tasks_path(@agent, identity: second.id)
    assert_select "#waiting_on_peer_tasks", count: 0
    assert_select "#inbound_tasks + .ui-group__rows .ui-row", count: 1, text: /From example\/robin/

    foreign_agent = create_user(name: "Stranger").agents.sole
    foreign_identity = create_concourse_agent(foreign_agent)
    get agent_peer_tasks_path(@agent, identity: foreign_identity.id)
    assert_select "#waiting_on_peer_tasks + .ui-group__rows .ui-row", count: 1
    assert_select "#inbound_tasks + .ui-group__rows .ui-row", count: 1

    second.destroy!
    get agent_peer_tasks_path(@agent)
    assert_select ".ui-row", count: 1, text: /To acme\/lee/
    assert_select "#inbound_tasks", count: 0 # a task from a network it left closes with it
  end

  test "none open says what will show; an agent off Concourse has no section for it" do
    get agent_path(@agent)
    assert_select "a", text: "Concourse tasks", count: 0

    create_concourse_agent(@agent)
    get agent_peer_tasks_path(@agent)
    assert_select ".settings__empty", text: /No open tasks\. Tasks #{@agent.name} sends or receives on Concourse show here until they’re settled\./
  end

  test "another person's agent's tasks are not found" do
    other = create_user(name: "Sam").agents.sole
    get agent_peer_tasks_path(other)
    assert_response :not_found
  end
end

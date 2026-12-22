require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::GroupTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @user = create_user(name: "Maya", email: "maya@example.test")
    @workspace = @user.personal_workspace
    @lead = @user.agents.sole
    @mid = @user.start_agent("Mid", workspace: @workspace)
    @leaf = @user.start_agent("Leaf", workspace: @workspace)
    @mid.update!(parent_id: @lead.id)
    @leaf.update!(parent_id: @mid.id)
    @lead_thread = create_conversation(@lead)
    @mid_thread = create_conversation(@mid)
    @leaf_thread = create_conversation(@leaf)
  end

  test "sorted? is true only when live and using default or recent sort" do
    [ nil, "", "recent" ].each do |sort|
      group = Workspace::Group.new(@workspace, { sort: sort }, waiting: [], threads: [ @lead_thread ])
      assert_predicate group, :sorted?, "sort=#{sort.inspect} should be sorted"
    end

    assert_not Workspace::Group.new(@workspace, { sort: "name" }, waiting: [], threads: [ @lead_thread ]).sorted?
    assert_not Workspace::Group.new(@workspace, { sort: "recent", q: "Mid" }, waiting: [], threads: [ @lead_thread ]).sorted?
    assert_not Workspace::Group.new(@workspace, { sort: "recent", agent_id: @lead.id }, waiting: [], threads: [ @lead_thread ]).sorted?
    assert_not Workspace::Group.new(@workspace, { sort: "recent", filter: "waiting" }, waiting: [], threads: [ @lead_thread ]).sorted?
  end

  test "agent_cards excludes archived threads and tallies waiting cards per agent" do
    archived_agent = @user.start_agent("Archived", workspace: @workspace)
    archived_thread = create_conversation(archived_agent)
    archived_thread.update!(archived_at: Time.current)

    waiting_lead_1 = awaiting_invocation(@lead_thread, "c-1")
    waiting_lead_2 = awaiting_invocation(@lead_thread, "c-2")
    waiting_mid = awaiting_invocation(@mid_thread, "c-3")

    group = Workspace::Group.new(@workspace, { lens: "cards" },
      waiting: [ waiting_lead_1, waiting_lead_2, waiting_mid ],
      threads: [ @lead_thread, @mid_thread, @leaf_thread, archived_thread ],
      week: Agent::Week.new(@user))

    cards = group.agent_cards
    assert_equal [ @lead.id, @mid.id, @leaf.id ], cards.map { it.agent.id }
    assert_equal [ 2, 1, 0 ], cards.map(&:waiting)
    assert_equal [ @workspace ] * 3, cards.map { it.agent.workspace }
  end

  test "tree selected_path, unlisted_manager, and waiting_below follow the reporting hierarchy and shown filter" do
    cards = [
      awaiting_invocation(@lead_thread, "t-lead-1"),
      awaiting_invocation(@mid_thread, "t-mid-1"),
      awaiting_invocation(@mid_thread, "t-mid-2"),
      awaiting_invocation(@leaf_thread, "t-leaf-1"),
      awaiting_invocation(@leaf_thread, "t-leaf-2"),
      awaiting_invocation(@leaf_thread, "t-leaf-3")
    ]
    threads = [ @lead_thread, @mid_thread, @leaf_thread ]

    full_tree = Workspace::Group::Tree.new(threads, nil, cards)
    assert_equal [], full_tree.selected_path(nil)
    assert_equal [ @lead.id, @mid.id, @leaf.id ], full_tree.selected_path(@leaf_thread)
    assert_equal [ @lead.id ], full_tree.selected_path(@lead_thread)
    assert_nil full_tree.unlisted_manager(@lead_thread)
    assert_nil full_tree.unlisted_manager(@leaf_thread)
    assert_equal 5, full_tree.waiting_below(@lead_thread)
    assert_equal 3, full_tree.waiting_below(@mid_thread)
    assert_equal 0, full_tree.waiting_below(@leaf_thread)

    filtered_tree = Workspace::Group::Tree.new(threads, Set[@lead_thread.id, @leaf_thread.id], cards)
    assert_equal @mid, filtered_tree.unlisted_manager(@leaf_thread)
    assert_nil filtered_tree.unlisted_manager(@lead_thread)
    assert_equal 0, filtered_tree.waiting_below(@lead_thread), "unshown reports are excluded from waiting_below"
  end

  private
    def awaiting_invocation(conversation, call_id)
      conversation.invocations.create!(task_id: "task-#{call_id}", call_id: call_id, tool_name: "send_email",
        arguments: { "to" => [ "ops@example.test" ] }, digest: "d-#{call_id}", state: "awaiting_person")
    end
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/query_count_helper"

# Answering a card re-broadcasts the badge for every member of the workspace;
# those SQL counts must stay flat as members grow (User.needs_you_counts, User#needs_you_count).
class BadgeCountQueriesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include QueryCountHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @team = Workspace.make(name: "Team", owner: @owner)
    @team_agent = @owner.start_agent("Team Helper", workspace: @team)
    @conv = create_conversation(@team_agent, durable_id: "team-1")
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/.*/wakes}).to_return(body: { rung: true }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "answering a card runs the same query count when the workspace's members double" do
    bob = add_member("Bob")
    ask(create_conversation(@owner.personal_workspace.agents.sole, durable_id: "owner-1"), "owner-q")
    ask(create_conversation(bob.personal_workspace.agents.sole, durable_id: "bob-1"), "bob-q")

    warm = ask(@conv, "warm")
    ask(@conv, "keep")
    first = ask(@conv, "first")
    second = ask(@conv, "second")

    post conversation_invocation_answer_path(@conv, warm), params: { answer: { text: "Warm" } }
    assert_response :see_other

    baseline = queries_in do
      post conversation_invocation_answer_path(@conv, first), params: { answer: { text: "Monday" } }
    end
    assert_response :see_other

    2.times do |i|
      member = add_member("Member#{i}")
      ask(create_conversation(member.personal_workspace.agents.sole, durable_id: "member-#{i}"), "member-#{i}-q")
    end

    assert_same_queries(baseline) do
      post conversation_invocation_answer_path(@conv, second), params: { answer: { text: "Tuesday" } }
    end
    assert_response :see_other
  end

  test "broadcast_badge sends each member's cross-workspace waiting count, including legacy cards without asked" do
    bob = add_member("Bob")
    personal_conv = create_conversation(@owner.personal_workspace.agents.sole, durable_id: "owner-personal")
    ask(personal_conv, "owner-personal-q")
    first = ask(@conv, "team-first")
    last = ask(@conv, "team-last")

    owner_stream = capture_turbo_stream_broadcasts([ @owner, :badge ]) do
      @bob_first_stream = capture_turbo_stream_broadcasts([ bob, :badge ]) do
        post conversation_invocation_answer_path(@conv, first), params: { answer: { text: "Monday" } }
      end
    end
    assert_response :see_other
    assert_equal 2, badge_value(owner_stream.sole)
    assert_equal 1, badge_value(@bob_first_stream.sole)

    legacy = personal_conv.invocations.find_by!(call_id: "owner-personal-q")
    legacy.update_columns(asked: nil)

    other_agent = @owner.start_agent("Other Personal")
    other_conv = create_conversation(other_agent, durable_id: "owner-other")
    disabled_legacy = ask(other_conv, "disabled-q")
    disabled_legacy.update_columns(asked: nil)
    other_agent.update!(disabled_tools: [ "ask_person" ])

    assert_equal @owner.needs_you.size, @owner.needs_you_count
    assert_equal 2, @owner.needs_you_count

    owner_last_stream = capture_turbo_stream_broadcasts([ @owner, :badge ]) do
      @bob_last_stream = capture_turbo_stream_broadcasts([ bob, :badge ]) do
        post conversation_invocation_answer_path(@conv, last), params: { answer: { text: "Tuesday" } }
      end
    end
    assert_response :see_other
    assert_equal 1, badge_value(owner_last_stream.sole)
    assert_equal 0, badge_value(@bob_last_stream.sole)
  end

  test "needs_you_count runs a single SQL query and matches needs_you" do
    personal_conv = create_conversation(@owner.personal_workspace.agents.sole, durable_id: "owner-personal-2")
    ask(personal_conv, "owner-q")
    ask(@conv, "team-q")
    expired = ask(@conv, "expired-q")
    expired.update_columns(expires_at: 1.minute.ago)

    mallory = create_user(name: "Mallory")
    ask(create_conversation(mallory.personal_workspace.agents.sole, durable_id: "mallory-1"), "mallory-q")

    ActiveRecord::Base.clear_query_caches_for_current_thread
    assert_queries_count(1) { assert_equal 2, @owner.needs_you_count }
    assert_equal @owner.needs_you.size, @owner.needs_you_count
  end

  private
    def add_member(name)
      create_user(name: name).tap do |user|
        @team.memberships.create!(user: user, role: "member")
      end
    end

    def ask(conversation, call_id)
      arguments = { "question" => "Question #{call_id}?" }
      digest = Invocation.digest_for(conversation, task_id: 7, call_id: call_id, tool: "ask_person", arguments: arguments)
      Invocation.receive(conversation, task_id: 7, call_id: call_id, tool: "ask_person", arguments: arguments, digest: digest)
      conversation.invocations.find_by!(call_id: call_id)
    end

    def badge_value(stream)
      element = Nokogiri::HTML.fragment(stream.to_s).at_css("#app_badge")
      Integer(element["data-badge-count-value"])
    end
end

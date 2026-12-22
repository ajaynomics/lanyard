require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# #1090: before the install's plan was lent by default (LentByDefaultTest),
# what an agent with no plan was sent stopped unsent (Conversation::Failure::PLAN_NEEDED).
# Lending it the install's sign-in (Subscriptions::LendingsController) still
# sends that, once, in order: a message as it was, a routine once more, saying
# when it was due. Each test builds such a thread as it was left (#stopped).
class PlanNeededBacklogTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @assistant = @owner.agents.sole
    @workspace = @assistant.workspace
    @workspace.update!(self_serve: true)
    @assistant.update_columns(model: "anthropic/claude-sonnet-5-5")
    @conversation = create_conversation(@assistant)
    @sent = []
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions\z}).to_return do |request|
      @sent << JSON.parse(request.body)
      { status: 202, body: { id: 30 + @sent.size, status: "placed" }.to_json }
    end
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "lent the install's sign-in, her three stopped messages go, each once; lending again, or after taking it back, sends nothing more" do
    3.times { stopped("Plan day #{it + 1}", "typed-#{it}") }

    lend(workspace_id: @workspace.id)
    assert_equal %w[ typed-0 typed-1 typed-2 ], sent_request_ids

    lend(workspace_id: @workspace.id)
    delete subscriptions_lending_path, params: { lending: { workspace_id: @workspace.id } }
    lend(workspace_id: @workspace.id)
    assert_equal %w[ typed-0 typed-1 typed-2 ], sent_request_ids, "none twice"
  end

  test "a routine that came due while she had no plan runs once, saying when it was due, however many times it came due" do
    routine = travel_to(Time.utc(2026, 12, 8, 15)) { @assistant.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    due = routine.next_run_at
    [ due, due + 1.day ].each { stopped("Brief me.", "routine:#{routine.id}:#{it.to_i}") }

    travel_to(due + 1.day + 3.hours) { lend(agent_id: @assistant.id) }

    assert_equal 1, @sent.size
    assert_match "routine:#{routine.id}:", sent_request_ids.sole
    zone = ActiveSupport::TimeZone[@assistant.time_zone] || ActiveSupport::TimeZone["UTC"]
    latest, earliest = [ due + 1.day, due ].map { Routine.in_words(it.in_time_zone(zone)) }
    assert_not_equal latest, earliest
    assert_includes @sent.sole.to_json, "your schedule (every day at 8am, due #{latest})", "the turn knows it is late, from its latest due time"
    travel_to(due + 1.day + 4.hours) { lend(agent_id: @assistant.id) }
    assert_equal 1, @sent.size, "never twice"
  end

  test "a stopped send from before her last accepted one is never sent on a lend, so nothing old replays into a live thread" do
    stopped("Long ago", "dropped")
    stopped("Went through", "accepted")
    @conversation.submissions.find_by!(request_id: "accepted").update_column(:accepted_at, Time.current)
    stopped("Since", "stopped")

    lend(workspace_id: @workspace.id)

    assert_equal %w[ stopped ], sent_request_ids
    assert_nil @conversation.submissions.find_by!(request_id: "dropped").accepted_at
  end

  test "a one-off routine that fired and is gone has its stopped run sent as it was" do
    once = travel_to(Time.utc(2026, 12, 8, 15)) { @assistant.routines.create!(once_at: Time.utc(2026, 12, 9, 6, 57), prompt: "Call the plumber.") }
    stopped("Call the plumber.", "routine:#{once.id}:#{Time.utc(2026, 12, 9, 6, 57).to_i}")
    once.destroy!

    lend(workspace_id: @workspace.id)

    assert_equal [ "routine:#{once.id}:#{Time.utc(2026, 12, 9, 6, 57).to_i}" ], sent_request_ids
  end

  test "a stopped routine run whose request id it can't read is sent as it was, and nothing raises" do
    stopped("Brief me.", "routine:not-a-number")

    lend(workspace_id: @workspace.id)

    assert_equal [ "routine:not-a-number" ], sent_request_ids
  end

  test "a workspace lent by hand before this existed is sent its stopped messages when asked, once however often" do
    2.times { stopped("Plan day #{it + 1}", "typed-#{it}") }
    @workspace.update!(install_sign_in: true)

    perform_enqueued_jobs { 2.times { @workspace.deliver_held_for_plan } }

    assert_equal %w[ typed-0 typed-1 ], sent_request_ids
  end

  test "lending one workspace sends nothing of another's" do
    other = create_user(name: "Sam", email: "sam@example.com").agents.sole
    other.workspace.update!(self_serve: true)
    other.update_columns(model: "anthropic/claude-sonnet-5-5")
    other_conversation = create_conversation(other)
    stopped("Mine", "sams", other_conversation)
    stopped("Hers", "robins")
    other.workspace.update!(install_sign_in: true) # lent too, by hand, and not asked for its stopped sends

    lend(workspace_id: @workspace.id)

    assert_equal %w[ robins ], sent_request_ids
    assert_nil other_conversation.submissions.sole.accepted_at
  end

  private
    def lend(**lending)
      sign_in_via_ajent
      perform_enqueued_jobs { post subscriptions_lending_path, params: { lending: } }
      assert_redirected_to subscriptions_path
    end

    # A send as the plan gate left it, before the install's plan was lent by default: prepared, never sent, its thread stopped.
    def stopped(content, request_id, conversation = @conversation)
      Conversation::Submission.prepare(conversation, content, request_id:, when_busy: "steer")
      conversation.update!(failure: Conversation::Failure::PLAN_NEEDED)
    end

    def sent_request_ids = @sent.map { it["requestId"] || it["request_id"] }
end

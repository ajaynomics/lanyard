require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ClickableHelperThreadsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActionCable::TestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in person
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "running helpers show under their main assistant in the sidebar and open as clickable threads" do
    helper = @conversation.helpers.create!(
      call_id: "call_helper_1",
      task: "Research multi-city flight rules for #33085",
      state: "running",
      calls: [ { "callId" => "c1", "name" => "read_file", "arguments" => { "path" => "app/models/flight.rb" }, "status" => "done" } ],
      call_count: 1,
      messages: [ { "text" => "Focus on business class legs", "at" => Time.current.iso8601 } ]
    )

    get conversation_page_path(@conversation)
    assert_response :success
    assert_select "#helpers_conversation_#{@conversation.id} a.tree-helper[href=?]",
      conversation_helper_path(@conversation, helper), text: /Research multi-city flight rules/

    get conversation_helper_path(@conversation, helper)
    assert_response :success
    assert_select "#helpers_conversation_#{@conversation.id} a.tree-helper[aria-current='page'][href=?]",
      conversation_helper_path(@conversation, helper)
    assert_select "#thread_helper_#{helper.id}" do
      assert_select ".ui-bubble__text", text: /Research multi-city flight rules for #33085/
      assert_select ".ui-bubble__text", text: /Focus on business class legs/
      assert_select "form.composer[action=?]", conversation_helper_messages_path(@conversation, helper)
      assert_select "button", text: "Cancel helper"
    end
  end

  test "a helper's own page goes by the person's Show assistant work, as the thread does" do
    helper = @conversation.helpers.create!(call_id: "call_helper_w", task: "Compare fares", state: "done", answer: "The morning one.", finished_at: Time.current,
      calls: [ { "callId" => "c1", "name" => "read_file", "arguments" => { "path" => "fares.csv" }, "status" => "done" } ], call_count: 1)

    get conversation_helper_path(@conversation, helper)
    assert_select ".chat-layout[data-show-work=false] .tool-call > .ui-trace.work"

    @user.update!(show_work: true)
    get conversation_helper_path(@conversation, helper)
    assert_select ".chat-layout[data-show-work=true]"
  end

  test "finished helper thread renders its answer and hides steer composer" do
    helper = @conversation.helpers.create!(
      call_id: "call_helper_2",
      task: "Summarize release notes",
      state: "done",
      answer: "## Summary\nAll **green**.",
      finished_at: Time.current
    )

    get conversation_helper_path(@conversation, helper)
    assert_response :success
    assert_select "#thread_helper_#{helper.id}" do
      assert_select ".ui-markdown strong", text: "green"
      assert_select "form.composer", count: 0
    end

    get agent_section_path(@agent, :helpers)
    assert_response :success
    assert_select "a[href=?]", conversation_helper_path(@conversation, helper), text: /Open helper/
  end

  test "another user cannot view someone else's helper thread" do
    helper = @conversation.helpers.create!(call_id: "call_helper_3", task: "Private research", state: "running")
    other = create_user(name: "Bob")
    sign_in_via_ajent(subject: "sub-bob", email: other.email, name: "Bob")

    get conversation_helper_path(@conversation, helper)
    assert_response :not_found
  end

  test "self-serve workspace hides sidebar helper list, inline Open thread link, and returns 404 for helper thread" do
    non_self_serve = @conversation.helpers.create!(call_id: "call_helper_open", task: "Visible link", state: "running")
    rendered_regular = ApplicationController.render(partial: "helpers/helper", locals: { helper: non_self_serve })
    assert_includes rendered_regular, conversation_helper_path(@conversation, non_self_serve)
    assert_includes rendered_regular, "Open thread"

    @agent.workspace.update!(self_serve: true)
    helper = @conversation.helpers.create!(call_id: "call_helper_ss", task: "Hidden task", state: "running")

    rendered_self_serve = ApplicationController.render(partial: "helpers/helper", locals: { helper: helper })
    assert_not_includes rendered_self_serve, "Open thread"

    get conversation_page_path(@conversation)
    assert_response :success
    assert_select "#helpers_conversation_#{@conversation.id}", count: 0

    get conversation_helper_path(@conversation, helper)
    assert_response :not_found
  end

  test "sidebar and helper-thread broadcasts fire only on create/state change and never for self-serve workspaces" do
    stream = [ @agent.workspace, :conversations ]
    target = "helpers_conversation_#{@conversation.id}"

    created = capture_turbo_stream_broadcasts(stream) do
      @helper = @conversation.helpers.create!(call_id: "call_helper_bc", task: "Track broadcast", state: "running")
    end
    assert created.any? { it["target"] == target }

    progress = capture_turbo_stream_broadcasts(stream) do
      @helper.update!(call_count: 2)
    end
    assert progress.none? { it["target"] == target }

    finished = capture_turbo_stream_broadcasts(stream) do
      @helper.update!(state: "done", answer: "Finished.", finished_at: Time.current)
    end
    assert finished.any? { it["target"] == target }

    @agent.workspace.update!(self_serve: true)
    self_serve = capture_turbo_stream_broadcasts(stream) do
      @ss_helper = @conversation.helpers.create!(call_id: "call_helper_bc_ss", task: "Self serve", state: "running")
    end
    assert self_serve.none? { it["target"] == target }

    ss_thread_broadcasts = capture_turbo_stream_broadcasts([ @conversation, "helper_#{@ss_helper.id}" ]) do
      @ss_helper.update!(call_count: 1)
    end
    assert_empty ss_thread_broadcasts
  end

  test "Workspace::Group skips helper queries when there are no threads" do
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| queries << payload[:sql] }
    assert_equal({}, Workspace::Group.send(:helpers_for, []))
    assert queries.none? { it.include?("helpers") }
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end
end

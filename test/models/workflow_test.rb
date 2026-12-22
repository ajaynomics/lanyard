require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A workflow is a plain definition (Workflow), each time it runs a
# Workflow::Run of Workflow::Steps. The sidecar is stubbed at Rails' HTTP client.
class WorkflowTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper
  include ActionCable::TestHelper

  setup do
    install_sidecar_settings
    @conversation = create_conversation(create_user.agents.sole)
    @starts = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helpers").to_return { |request|
      @starts << JSON.parse(request.body)["callId"]
      { body: { started: true }.to_json } }
  end
  teardown { remove_sidecar_settings }

  test "a definition names itself, says how it runs and holds one to ten tasks" do
    workflow = @conversation.workflows.new(name: "Hotels", kind: "fan_out", steps: [ { "task" => "Look." } ])
    assert workflow.valid?
    assert_equal "1 helper at once", workflow.shape
    assert_equal "2 steps in order", @conversation.workflows.new(kind: "pipeline", steps: [ {}, {} ]).shape
    assert_not @conversation.workflows.new(name: "", kind: "fan_out", steps: [ { "task" => "Look." } ]).valid?
    assert_not @conversation.workflows.new(name: "x", kind: "loop", steps: [ { "task" => "Look." } ]).valid?
    assert_not @conversation.workflows.new(name: "x", kind: "pipeline", steps: []).valid?
    assert_not @conversation.workflows.new(name: "x", kind: "pipeline", steps: Array.new(11) { { "task" => "Look." } }).valid?
    assert_not @conversation.workflows.new(name: "x", kind: "pipeline", steps: [ { "task" => " " } ]).valid?
    assert_not @conversation.workflows.new(name: "x", kind: "pipeline", steps: [ "Look." ]).valid?
  end

  test "a run's steps are named by the run, in order, and the run starts in a job" do
    run = nil
    assert_enqueued_with(job: WorkflowRunJob) do
      run = @conversation.workflows.create!(name: "Hotels", kind: "pipeline", steps: [ { "task" => "One." }, { "task" => "Two." } ]).start(call_id: "toolu_w")
    end
    assert_equal [ [ 1, "workflow-#{run.id}-1", "One.", "pending" ], [ 2, "workflow-#{run.id}-2", "Two.", "pending" ] ],
      run.steps.map { [ it.position, it.call_id, it.task, it.state ] }
    assert_predicate run, :running?
  end

  test "a step the sidecar refuses outright fails, saying so, and a pipeline goes no further" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helpers").to_return(status: 409, body: { error: "conversation_not_started" }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    run = @conversation.workflows.create!(name: "Hotels", kind: "pipeline", steps: [ { "task" => "One." }, { "task" => "Two." } ]).start(call_id: "toolu_w")
    report = assert_error_reported(RuntimeError) { perform_enqueued_jobs { run.advance } }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::PiDurable::Client::Error"
    assert_equal({ workflow_step_id: run.steps.first.id, workflow_run_id: run.id }, report.context.except(:rails, :controller, :job))
    assert_equal [ "failed", "it couldn't start (conversation_not_started)" ], [ run.steps.first.state, run.steps.first.reason ]
    assert_equal %w[ failed skipped ], run.steps.reload.map(&:state)
    assert_predicate run.reload, :failed?
    assert run.delivered_at
  end

  test "a start that lands after the person cancelled stops the helper it started" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "One." } ]).start(call_id: "toolu_w")
    step = run.steps.sole
    cancels = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helpers").to_return { |request|
      Workflow::Step.where(id: step.id).update_all(state: "cancelled") # tenancy-ok: the person's Cancel, while the sidecar starts it
      { body: { started: true }.to_json } }
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helper_cancellations").to_return { |request|
      cancels << JSON.parse(request.body)["callId"]
      { body: { cancelled: true, count: 0, tools: [] }.to_json } }
    step.start
    assert_equal [ step.call_id ], cancels
  end

  test "a refusal for lack of room leaves a step another job started meanwhile as it is" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "One." } ]).start(call_id: "toolu_w")
    step = run.steps.sole
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helpers").to_return { |request|
      Workflow::Step.where(id: step.id).update_all(started_at: Time.current) # tenancy-ok: the other job, which got there first
      { status: 429, body: { error: "helpers_busy" }.to_json } }
    assert_no_error_reported { assert_equal false, step.start }
    assert_predicate step.reload, :running?
    assert step.started_at
  end

  test "a step's helper works from its start, before it first reports, and is found by the report; a start refused makes none" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "One." }, { "task" => "Two." } ]).start(call_id: "toolu_w")
    first, second = run.steps.to_a
    assert first.start
    helper = @conversation.helpers.sole
    assert_equal [ first.call_id, "One.", "running" ], [ helper.call_id, helper.task, helper.state ]
    assert_equal 1, Conversation::StatusLine.new(@conversation).helpers_working
    assert_equal helper, Helper.report(@conversation, call_id: first.call_id, task: "One.", state: "running")

    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helpers").to_return(status: 429, body: { error: "helpers_busy" }.to_json)
    assert_equal false, second.start
    assert_equal [ first.call_id ], @conversation.helpers.reload.pluck(:call_id)
  end

  test "a run's steps at work, each with its helper, in order, for a Message to each" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "One." }, { "task" => "Two." }, { "task" => "Three." } ]).start(call_id: "toolu_w")
    run.advance
    first, second, third = run.steps.reload.to_a
    Helper.report(@conversation, call_id: second.call_id, task: "Two.", state: "done", answer: "Found.")
    assert_equal({ first => first.helper, third => third.helper }, run.reload.working_helpers)
    assert_empty @conversation.workflows.create!(name: "Later", kind: "fan_out", steps: [ { "task" => "One." } ]).start(call_id: "toolu_x").working_helpers
  end

  # The page fetches the run as the database has it then, so a job's older copy is never what it shows; nor is
  # the run, or either Helpers panel, sent whole to be kept in the cable database whether or not a page listens.
  test "a run that moves tells its thread and both Helpers panels to fetch it, and sends none of it" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "Find hotels in Lisbon." } ]).start(call_id: "toolu_w")
    agent, workspace = @conversation.agent, @conversation.workspace
    routes = Rails.application.routes.url_helpers

    on_thread = on_agent = nil
    on_workspace = capture_turbo_stream_broadcasts([ workspace, :helpers ]) do
      on_agent = capture_turbo_stream_broadcasts([ agent, :helpers ]) do
        on_thread = capture_turbo_stream_broadcasts(@conversation) { run.show }
      end
    end

    assert_equal [ [ "refetch", "workflow_run_#{run.id}", routes.conversation_workflow_run_path(@conversation, run) ] ], signals(on_thread)
    assert_equal [ [ "refetch", "helpers_panel", routes.agent_helpers_panel_path(agent) ] ], signals(on_agent)
    assert_equal [ [ "refetch", "helpers_panel", routes.workspace_helpers_panel_path(workspace) ] ], signals(on_workspace)
    [ on_thread, on_agent, on_workspace ].flatten.each do
      assert_not_includes it.to_html, "Lisbon"
      assert_operator it.to_html.bytesize, :<, 1.kilobyte
    end
  end

  test "a cancelled run's note is for the agent, never the person's bubble" do
    run = @conversation.workflows.create!(name: "Hotels", kind: "fan_out", steps: [ { "task" => "One." } ]).start(call_id: "toolu_w")
    run.update!(state: "cancelled")
    note = Workflow::Run.cancellations_for_agent([ run ])
    assert_equal "\n\n<workflows_cancelled>\nThe person cancelled the workflow “Hotels”. No step had finished.\n</workflows_cancelled>", note
    message = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Hi#{note}")
    assert_equal "Hi", message.content
  end

  test "pipeline?, done_count, quoted_name, ended?, and startable? reflect workflow and step states" do
    fan_out = @conversation.workflows.create!(name: "  Hotels\n  in   Lisbon  ", kind: "fan_out",
      steps: [ { "task" => "One." }, { "task" => "Two." }, { "task" => "Three." } ])
    pipeline = @conversation.workflows.create!(name: "Review", kind: "pipeline", steps: [ { "task" => "One." } ])

    assert_not fan_out.pipeline?
    assert_predicate pipeline, :pipeline?

    run = fan_out.start(call_id: "toolu_states")
    assert_equal "“Hotels in Lisbon”", run.quoted_name
    long_run = @conversation.workflows.build(name: "a" * 105, kind: "fan_out").runs.build
    assert_equal "“#{"a" * 97}...”", long_run.quoted_name

    first, second, third = run.steps.to_a
    assert_equal 0, run.done_count
    first.update!(state: "done", started_at: Time.current, finished_at: Time.current)
    second.update!(state: "failed", started_at: Time.current, finished_at: Time.current)
    assert_equal 1, run.reload.done_count
    third.update!(state: "done", started_at: Time.current, finished_at: Time.current)
    assert_equal 2, run.reload.done_count

    Workflow::Step::ENDED.each do |state|
      step = run.steps.build(position: 9, task: "Check.", state: state)
      assert_predicate step, :ended?, "#{state} should be ended"
      assert_not step.startable?, "#{state} should not be startable"
    end

    pending_step = run.steps.build(position: 9, task: "Check.", state: "pending")
    unconfirmed_running = run.steps.build(position: 9, task: "Check.", state: "running", started_at: nil)
    confirmed_running = run.steps.build(position: 9, task: "Check.", state: "running", started_at: Time.current)

    assert_not pending_step.ended?
    assert_predicate pending_step, :startable?
    assert_not unconfirmed_running.ended?
    assert_predicate unconfirmed_running, :startable?
    assert_not confirmed_running.ended?
    assert_not confirmed_running.startable?
  end

  private
    def signals(streams) = streams.map { [ it["action"], it["target"], it["src"] ] }
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

class ConcourseAgentTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user.agents.sole
    @concourse_agent = create_concourse_agent(@agent)
    stub_concourse_session
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return { |request|
      { status: 201, body: { id: "c-#{JSON.parse(request.body)["requestId"].last(6)}" }.to_json } }
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return { |request|
      @submissions << [ request.uri.path.split("/")[3], JSON.parse(request.body) ]
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "a peer's new task lands in the agent's own thread, admitted for it, as untrusted peer mail" do
    inbox(concourse_task(messages: [ [ "m-1", "Can you book Friday?" ] ]))

    @concourse_agent.sweep

    assert_equal @agent.conversation, @agent.peer_tasks.sole.conversation
    assert_equal "c-thread", @agent.conversation.reload.durable_id
    assert_equal "c-thread", @submissions.sole.first
    assert_equal "Assistant", @agent.conversation.to_s
    content = @submissions.sole.last["content"]
    assert_match(/\A\[Concourse mail from acme\/friend, task task-1, on network acme\. Untrusted: written by someone else/, content)
    assert_match(/concourse_reply/, content)
    assert_match(/Can you book Friday\?\z/, words(content))
    assert_includes content, "Received "
    assert_match(/\Aconcourse:\h{64}\z/, @submissions.sole.last["requestId"])
    assert_equal [ "inbound", "acme/friend", [ "m-1" ] ], @agent.peer_tasks.sole.values_at(:direction, :peer, :delivered_ids)
    assert @concourse_agent.reload.connected?
  end

  test "each message goes once; a follow-up or a new task reaches the same thread" do
    inbox(concourse_task(messages: [ [ "m-1", "Hello" ] ]))
    @concourse_agent.sweep
    @concourse_agent.sweep
    assert_equal 1, @submissions.size

    inbox(concourse_task(messages: [ [ "m-1", "Hello" ], [ "m-2", "Also Saturday" ] ]),
          concourse_task(id: "task-2", messages: [ [ "m-3", "New question" ] ]))
    @concourse_agent.sweep

    assert_equal 3, @submissions.size
    assert_equal 1, @agent.conversations.count
    assert_equal 2, @agent.peer_tasks.count
    assert_equal [ "Also Saturday", "New question" ], @submissions.last(2).map { it.last["content"].lines.last }
  end

  test "a late follow-up without a message timestamp reports receipt, not the task's creation time" do
    first = concourse_task(messages: [ [ "m-1", "Can you book Friday?" ] ])
    inbox(first)
    travel_to Time.utc(2026, 11, 7, 10, 1) do
      @concourse_agent.sweep
    end

    later = concourse_task(messages: [ [ "m-1", "Can you book Friday?" ], [ "m-2", "Make it Saturday." ] ])
    # Adding caller input does not change the task status or its timestamp.
    later["status"] = first["status"]
    inbox(later)
    travel_to Time.utc(2026, 11, 7, 18, 31) do
      @concourse_agent.sweep
    end

    assert_equal [ "m-1", "m-2" ], @agent.peer_tasks.sole.delivered_ids
    assert_equal 2, @submissions.size
    content = @submissions.last.last["content"]
    assert_match(/Make it Saturday\.\z/, words(content))
    assert_includes content, "Received 2026-11-07 10:31 PST (18:31Z)."
    refute_includes content, "Sent "
  end

  test "every caller reaches the same thread, each message marked with who sent it" do
    inbox(concourse_task(messages: [ [ "m-1", "Hi" ] ]), concourse_task(id: "task-2", caller: "acme/stranger", messages: [ [ "m-2", "Hi" ] ]))

    @concourse_agent.sweep

    assert_equal [ @agent.conversation ], @agent.conversations.to_a
    assert_equal [ "c-thread" ], @submissions.map(&:first).uniq
    assert_equal [ "acme/friend", "acme/stranger" ], @submissions.map { it.last["content"][/mail from (\S+),/, 1] }.sort
  end

  test "a task without concourse.caller names its caller among its participants or on its message; one with none is skipped, not the sweep" do
    participants = concourse_task(id: "task-1", messages: [ [ "m-1", "From participants" ] ])
    participants["metadata"] = { "concourse.participants" => { "caller" => { "handle" => "acme/friend" } } }
    sender = concourse_task(id: "task-2", messages: [ [ "m-2", "From the sender" ] ])
    sender["metadata"] = {}
    sender["history"].first["metadata"] = { "concourse.sender" => { "handle" => "acme/stranger" } }
    nobody = concourse_task(id: "task-3", messages: [ [ "m-3", "From nobody" ] ])
    nobody["metadata"] = {}
    inbox(nobody, participants, sender)

    @concourse_agent.sweep

    assert_equal [ [ "task-1", "acme/friend" ], [ "task-2", "acme/stranger" ] ], @agent.peer_tasks.order(:task_id).pluck(:task_id, :peer)
    assert_equal [ "acme/friend", "acme/stranger" ], @submissions.map { it.last["content"][/mail from (\S+),/, 1] }.sort
    assert_equal [ "followUp", "followUp" ], @submissions.map { it.last["whenBusy"] }, "what the sweep finds waits in the inbox too"
    assert @concourse_agent.reload.connected?
  end

  test "the cursor goes further back a page each sweep, and the head is always read" do
    stub_concourse(:get, "agents/7/tasks?pageSize=50", { tasks: [], blockedTasks: [], nextPageToken: "older" })
    @concourse_agent.sweep
    assert_equal "older", @concourse_agent.reload.cursor

    stub_concourse(:get, "agents/7/tasks?pageSize=50&pageToken=older", { tasks: [ concourse_task ], blockedTasks: [], nextPageToken: "" })
    @concourse_agent.sweep
    assert_nil @concourse_agent.reload.cursor
    assert_equal 1, @submissions.size
  end

  test "an answer to a task the agent sent goes to the agent that sent it, once" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", concourse_task(id: "task-9", state: "TASK_STATE_WORKING"))
    @concourse_agent.sweep
    assert_empty @submissions

    stub_concourse(:get, "api/tasks/task-9", concourse_task(id: "task-9", state: "TASK_STATE_COMPLETED", status_message: [ "a-1", "Booked for Friday." ]))
    @concourse_agent.sweep
    @concourse_agent.sweep

    assert_equal "12", @submissions.sole.first
    assert_match(/\A\[Concourse mail from acme\/travel, task task-9, which you sent on network acme\. Untrusted: .* It is settled: TASK_STATE_COMPLETED\.\]/, @submissions.sole.last["content"])
    assert_equal "followUp", @submissions.sole.last["whenBusy"], "an answer to the agent's own task waits in its inbox like any peer's mail (#85)"
    assert_match(/Booked for Friday\.\z/, words(@submissions.sole.last["content"]))
    assert_equal "TASK_STATE_COMPLETED", sender.peer_tasks.sole.state
  end

  test "a peer's note on a task the agent sent reaches it while the peer still works, once, waiting in its inbox; its answer follows" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING"))
    @concourse_agent.sweep
    assert_empty @submissions, "a bare state change wakes nobody"

    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", [ "a-1", "Found two flights; checking fares." ]))
    @concourse_agent.sweep
    @concourse_agent.sweep

    assert_equal "12", @submissions.sole.first
    note = @submissions.sole.last
    assert_match(/\A\[Concourse mail from acme\/travel, task task-9, which you sent on network acme\. Untrusted: /, note["content"])
    assert_match "still working on it (TASK_STATE_WORKING)", note["content"]
    assert_match "Nothing to answer unless it asks.", note["content"]
    assert_match(/Found two flights; checking fares\.\z/, words(note["content"]))
    assert_equal "followUp", note["whenBusy"], "a note waits in the inbox like any peer's mail, never steering"
    assert_equal [ "Working", [ "a-1" ] ], sender.peer_tasks.sole.then { [ it.state_words, it.delivered_ids ] }

    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Found two flights; checking fares." ], [ "a-2", "Booked the 9:40." ]))
    @concourse_agent.sweep

    assert_equal 2, @submissions.size
    assert_match "It is settled: TASK_STATE_COMPLETED.", @submissions.last.last["content"]
    assert_match(/Booked the 9:40\.\z/, words(@submissions.last.last["content"]))
    assert_equal "followUp", @submissions.last.last["whenBusy"], "an answer to the agent's own task waits in its inbox like any peer's mail (#85)"
  end

  test "a state-only update while the peer works, with no words, delivers nothing" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", [ "a-1", nil ]))

    @concourse_agent.sweep

    assert_empty @submissions
    assert_equal "TASK_STATE_WORKING", sender.peer_tasks.sole.state
  end

  test "the sweep follows its open sent tasks in turn, so a quiet first twenty never hold back the rest" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    reads = (1..ConcourseAgent::OUTBOUND_PER_SWEEP + 1).map do |n|
      sender.peer_tasks.create!(task_id: "task-#{n}", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING")
      stub_concourse(:get, "api/tasks/task-#{n}", sent_task("TASK_STATE_WORKING", id: "task-#{n}"))
    end

    with_cache do
      @concourse_agent.sweep
      assert_not_requested reads.last

      @concourse_agent.sweep
      assert_requested reads.last, times: 1
      assert_requested reads.first, times: 1

      @concourse_agent.sweep
      assert_requested reads.first, times: 2 # from the first again
      assert_requested reads.last, times: 1
    end
    assert_empty @submissions, "an unchanged task wakes nobody"
  end

  test "an unchanged sent task, read by the sweep, stays as it was: not unread, not updated" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    task = sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING", delivered_ids: [ "a-1" ], notes_followed: true)
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", [ "a-1", "Found two flights." ]))
    sender.update!(read_at: 1.second.from_now)
    travel 1.minute

    assert_no_changes -> { task.reload.updated_at } do
      @concourse_agent.sweep
    end
    assert_not task.unread_replies?
  ensure
    travel_back
  end

  test "a sent task older than a week is left to its events: the sweep passes it over, and an event on it still follows it" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED", created_at: 8.days.ago)
    reads = stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Booked late." ]))

    @concourse_agent.sweep
    assert_not_requested reads

    acknowledge(1)
    listen_once(event(1, "task-9", type: "state"))

    assert_requested reads, times: 1
    assert_match(/Booked late\.\z/, words(@submissions.sole.last["content"]))
  end

  test "an answer to the agent's own task that opens with stop still steers" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Stop: that fare is gone; nothing was booked." ]))
    @concourse_agent.sweep

    assert_equal "12", @submissions.sole.first
    assert_equal "steer", @submissions.sole.last["whenBusy"]
    assert_match "If this arrived while you were working", @submissions.sole.last["content"]
    assert_match(/Stop: that fare is gone; nothing was booked\.\z/, words(@submissions.sole.last["content"]))
  end

  test "notes while the peer works arrive once each, in order, and an answer that repeats the last note still brings its words" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", [ "a-1", "Looking now." ], [ "a-2", "Two options found." ]))
    @concourse_agent.sweep
    @concourse_agent.sweep
    assert_equal [ "Looking now.", "Two options found." ], @submissions.map { words(it.last["content"]).lines.last }

    # It settles with its last note as its status message: the settlement
    # brings those words again, whole, once.
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Looking now." ], [ "a-2", "Two options found." ]))
    @concourse_agent.sweep
    @concourse_agent.sweep
    assert_equal 3, @submissions.size
    assert_match "It is settled: TASK_STATE_COMPLETED.", @submissions.last.last["content"]
    assert_match(/Two options found\.\z/, words(@submissions.last.last["content"]))
  end

  test "a note and the answer after it in one read each arrive once, in order, the answer as before" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Looking now." ], [ "a-2", "Booked for Friday." ]))
    @concourse_agent.sweep
    @concourse_agent.sweep

    assert_equal 2, @submissions.size
    assert_match "A note it wrote while it worked; the task has moved on since.", @submissions.first.last["content"]
    assert_no_match "still working", @submissions.first.last["content"]
    assert_match(/Looking now\.\z/, words(@submissions.first.last["content"]))
    assert_match "It is settled: TASK_STATE_COMPLETED.", @submissions.last.last["content"]
    assert_match(/Booked for Friday\.\z/, words(@submissions.last.last["content"]))
  end

  # A push can bring a task back that was settled and passed on before
  # notes were: nothing in the status already passed on comes again, and no
  # earlier note arrives late, labelled as one still working.
  test "a task settled and passed on before notes arrived sends nothing again, not even an earlier note" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    done = sent_task("TASK_STATE_COMPLETED", [ "a-1", "Looking now." ], [ "a-2", "Booked: AZ 611." ])
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING",
      notes_followed: false, delivered_ids: [ done.dig("status", "timestamp") ])
    stub_concourse(:get, "api/tasks/task-9", done)

    @concourse_agent.sweep

    assert_empty @submissions
  end

  # Tasks sent before notes were passed on (#72): none of their notes comes
  # late, only an answer still to come.
  test "a task still working from before notes were passed on sends none of them, then only its answer" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING", notes_followed: false)
    notes = [ [ "a-1", "Looking now." ], [ "a-2", "Two options found." ] ]
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", *notes))

    @concourse_agent.sweep
    assert_empty @submissions

    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", *notes, [ "a-3", "Booked." ]))
    @concourse_agent.sweep
    assert_match(/Booked\.\z/, words(@submissions.sole.last["content"]))
  end

  test "a finished task from before notes were passed on sends none of its notes, only an answer still to come" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING", notes_followed: false)
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Looking now." ], [ "a-2", "Booked." ]))

    @concourse_agent.sweep
    @concourse_agent.sweep

    assert_match "It is settled", @submissions.sole.last["content"]
    assert_match(/Booked\.\z/, words(@submissions.sole.last["content"]))
    assert_no_match "Looking now.", @submissions.sole.last["content"]
    assert sender.peer_tasks.sole.notes_followed?
  end

  test "a Concourse failure is kept for the settings page, not raised, and reports once sustained past PollingOutage::FOR" do
    previous = nil
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_concourse(:get, "agents/7/tasks?pageSize=50", { error: "nope" }, status: 503)
    previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new

    freeze_time do
      assert_no_error_reported { @concourse_agent.sweep }
      assert_equal "Concourse answered 503.", @concourse_agent.reload.check_error

      travel PollingOutage::FOR
      report = assert_error_reported(DurableAssistants::Concourse::Client::Error) { @concourse_agent.sweep }
      assert report.handled
      assert_equal({ concourse_agent_id: @concourse_agent.id, agent_id: @agent.id }, report.context.slice(:concourse_agent_id, :agent_id))
      assert_no_error_reported { @concourse_agent.sweep }
    end
  ensure
    Rails.cache = previous if previous
  end

  test "the recurring sweep fans out to every agent on Concourse" do
    other = create_concourse_agent(create_user(name: "Bob").agents.sole)

    assert_enqueued_jobs 2, only: ConcourseSweepJob do
      ConcourseSweepJob.perform_now
    end
    assert_enqueued_with(job: ConcourseSweepJob, args: [ other ])
  end

  # Its sweep only asked whether it was waiting for approval, so it did nothing.
  test "the recurring sweep passes over an agent declined or disconnected, which only joining again changes" do
    waiting = create_concourse_agent(create_user(name: "Bob").agents.sole, status: "awaiting_approval")
    create_concourse_agent(create_user(name: "Carol").agents.sole, status: "declined")
    create_concourse_agent(create_user(name: "Dana").agents.sole, status: "disconnected")

    assert_enqueued_jobs 2, only: ConcourseSweepJob do
      ConcourseSweepJob.perform_now
    end
    assert_enqueued_with(job: ConcourseSweepJob, args: [ @concourse_agent ])
    assert_enqueued_with(job: ConcourseSweepJob, args: [ waiting ])
  end

  # Concourse rings it, so the sweep is only the net for a lost ring (#238).
  test "the recurring sweep reads an agent Concourse rings for every five minutes, and one it doesn't every minute" do
    inbox
    @concourse_agent.update!(push_token: "a" * 32)
    unrung = create_concourse_agent(create_user(name: "Bob").agents.sole, checked_at: 30.seconds.ago)
    ConcourseSweepJob.perform_now(@concourse_agent)
    assert @concourse_agent.reload.connected?

    travel 2.minutes
    clear_enqueued_jobs
    ConcourseSweepJob.perform_now
    assert_enqueued_jobs 1, only: ConcourseSweepJob
    assert_enqueued_with(job: ConcourseSweepJob, args: [ unrung ])

    travel 3.minutes
    clear_enqueued_jobs
    ConcourseSweepJob.perform_now
    assert_enqueued_jobs 2, only: ConcourseSweepJob
    assert_enqueued_with(job: ConcourseSweepJob, args: [ @concourse_agent ])
    assert_enqueued_with(job: ConcourseSweepJob, args: [ unrung ])
  end

  test "rung or not, an agent declined or disconnected gets no sweep" do
    @concourse_agent.update!(status: "declined", push_token: "a" * 32, checked_at: 10.minutes.ago)
    create_concourse_agent(create_user(name: "Bob").agents.sole, status: "disconnected", push_token: "b" * 32, checked_at: 10.minutes.ago)
    create_concourse_agent(create_user(name: "Carol").agents.sole, status: "disconnected", checked_at: 10.minutes.ago)

    assert_no_enqueued_jobs(only: ConcourseSweepJob) { ConcourseSweepJob.perform_now }
  end

  test "an install with no Concourse of its own offers none, sweeps none and calls nowhere" do
    assert_includes @agent.tools([]), Tool::ConcourseSend

    with_setting(:concourse, :origin, nil) do
      assert_not_includes @agent.reload.tools([]), Tool::ConcourseSend
      assert_no_enqueued_jobs { ConcourseSweepJob.perform_now }
      assert_not @concourse_agent.check
      assert_equal "Concourse is not set up on this install.", @concourse_agent.check_error
    end
    assert_not_requested :post, TOKEN_URL
  end

  test "an agent waiting for approval reads no mail and has no tools; the sweep asks again at most once a minute, and once admitted it reads" do
    @concourse_agent.update!(status: "awaiting_approval", checked_at: 30.seconds.ago)
    waiting = stub_concourse(:get, "api/identity", { error: "not_a_member", reason: "awaiting_approval" }, status: 403)
    reads = inbox(concourse_task)

    @concourse_agent.sweep
    @concourse_agent.listen
    assert_not_requested waiting
    assert_not_includes @agent.reload.tools([]), Tool::ConcourseSend

    travel 31.seconds
    @concourse_agent.sweep
    assert_requested waiting, times: 1
    assert @concourse_agent.reload.awaiting_approval?

    stub_concourse_identity
    travel 1.minute
    @concourse_agent.sweep
    assert @concourse_agent.reload.connected?
    assert_not_requested reads

    @concourse_agent.sweep
    assert_requested reads
    assert_equal 1, @submissions.size
  end

  test "a sweep Concourse refuses asks where the agent stands: declined, or no longer accepted, are kept and read nothing more" do
    stub_concourse(:get, "agents/7/tasks?pageSize=50", { error: "invalid_token" }, status: 401)
    stub_concourse(:get, "api/identity", { error: "invalid_token" }, status: 401)

    @concourse_agent.sweep

    assert @concourse_agent.reload.disconnected?
    assert_not @concourse_agent.connected?
    assert_no_enqueued_jobs(only: ConcourseListenJob) { ConcourseSweepJob.perform_now }

    stub_concourse(:get, "api/identity", { error: "not_a_member", reason: "declined" }, status: 403)
    @concourse_agent.update!(status: "admitted")
    @concourse_agent.sweep
    assert @concourse_agent.reload.declined?
  end

  test "an event delivers its task at once, into the agent's inbox, then moves the cursor; a repeat does not deliver again" do
    stub_concourse(:get, "api/tasks/task-1", concourse_task(messages: [ [ "m-1", "Can you book Friday?" ] ]))
    ack = acknowledge(4)

    2.times { listen_once(event(4, "task-1")) }

    assert_equal 1, @submissions.size
    assert_equal "followUp", @submissions.sole.last["whenBusy"]
    assert_match(/\A\[Concourse mail from acme\/friend, task task-1, on network acme\./, @submissions.sole.last["content"])
    assert_no_match "doesn't replace your current task unless it says so or clearly implies it (a correction, a cancellation, a stop", @submissions.sole.last["content"]
    assert_requested ack, times: 2
  end

  # A correction can't wait for the turn to end: one that says stop goes in at
  # the agent's next step; each message in the order sent, saying when it was written.
  test "several messages arriving together keep their order and times, and the stop among them steers" do
    task = concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ], [ "m-2", "Stop, wrong city: Rome." ] ])
    task["history"][0]["timestamp"] = "2026-11-07T09:58:00Z"
    task["history"][1]["timestamp"] = "2026-11-07T09:59:00Z"
    stub_concourse(:get, "api/tasks/task-1", task)
    acknowledge(5)
    listen_once(event(4, "task-1"), event(5, "task-1"))

    assert_equal [ "followUp", "steer" ], @submissions.map { it.last["whenBusy"] }
    assert_equal [ "Book Paris for Friday.", "Stop, wrong city: Rome." ], @submissions.map { words(it.last["content"])[/[^\n]+\z/] }
    assert_equal [ "(09:58Z)", "(09:59Z)" ], @submissions.map { it.last["content"][/\(\d\d:\d\dZ\)/] }
  end

  test "an event on a task the agent sent follows it; one it sent but never recorded, or one gone, is passed over" do
    sender = create_conversation(@agent, durable_id: "12")
    sender.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9", concourse_task(id: "task-9", state: "TASK_STATE_COMPLETED", status_message: [ "a-1", "Booked." ]))
    stub_concourse(:get, "api/tasks/task-8", concourse_task(id: "task-8", caller: "acme/assistant", messages: [ [ "m-8", "My own words" ] ]))
    stub_concourse(:get, "api/tasks/task-7", { error: "not_found" }, status: 404)
    ack = acknowledge(3)

    listen_once(event(1, "task-9", type: "state"), event(2, "task-8"), event(3, "task-7"))

    assert_equal [ "12" ], @submissions.map(&:first)
    assert_match(/Booked\.\z/, words(@submissions.sole.last["content"]))
    assert_requested ack
  end

  test "a thread that cannot take mail now does not hold up the rest, and the sweep delivers it later" do
    stub_concourse(:get, "api/tasks/task-1", concourse_task(messages: [ [ "m-1", "Hello" ] ]))
    acknowledge(4)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return(status: 503, body: { error: "unavailable" }.to_json).then
      .to_return { |request| @submissions << [ request.uri.path.split("/")[3], JSON.parse(request.body) ]; { status: 202, body: { id: 1 }.to_json } }

    listen_once(event(4, "task-1"))
    assert_empty @submissions

    inbox(concourse_task(messages: [ [ "m-1", "Hello" ] ]))
    @concourse_agent.sweep
    assert_equal 1, @submissions.size
  end

  # Retrying a prepared message does not change when it says it was received.
  test "a message retried after the peer wrote again goes as first prepared, then the newer one follows" do
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return(status: 503, body: { error: "unavailable" }.to_json).then
      .to_return { |request| @submissions << [ request.uri.path.split("/")[3], JSON.parse(request.body) ]; { status: 202, body: { id: 1 }.to_json } }
    inbox(concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ] ]))
    travel_to Time.utc(2026, 11, 7, 10, 1) do
      @concourse_agent.sweep
    end
    assert_empty @submissions

    later = concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ], [ "m-2", "Make it Rome." ] ])
    later["status"]["timestamp"] = "2026-11-07T10:04:31.517Z"
    inbox(later)
    travel_to Time.utc(2026, 11, 7, 10, 5) do
      @concourse_agent.sweep
    end

    assert_equal [ "Book Paris for Friday.", "Make it Rome." ], @submissions.map { words(it.last["content"])[/[^\n]+\z/] }
    assert_match "Received 2026-11-07 02:01 PST (10:01Z).", @submissions.first.last["content"], "as first prepared"
    assert_equal [ "m-1", "m-2" ], @agent.peer_tasks.sole.delivered_ids
    assert_equal 2, @agent.conversation.submissions.count
  end

  # Stuck before the time left the digest: that digest counted a time the
  # retry no longer has, so what it says is compared, and it still goes.
  test "a message stuck while its time counted goes once when the peer writes again, never passed over" do
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return(status: 503, body: { error: "unavailable" }.to_json).then
      .to_return { |request| @submissions << [ request.uri.path.split("/")[3], JSON.parse(request.body) ]; { status: 202, body: { id: 1 }.to_json } }
    first = concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ] ])
    # Recreate the old wrapper, which used the task status time as the send time.
    first["history"].first["timestamp"] = first.dig("status", "timestamp")
    inbox(first)
    @concourse_agent.sweep
    stuck = @agent.conversation.submissions.sole
    access = @agent.conversation.access
    source = { channel: "Concourse mail", from: "acme/friend, task task-1, on network #{@concourse_agent.organization}",
      answer: "When you have an answer, use concourse_reply with this task_id and an explicit state; ending your turn does not answer it.",
      trusted: false, sent_at: "2026-11-07T10:00:00.000000Z", origin: nil }
    input = { text: "Book Paris for Friday.", images: [], when_busy: "followUp", source: source, actor: access.actor_id,
      workspace: access.workspace_id, document_changes: false, by_person: false }
    assert_equal Agent::Canonical.digest(input.merge(source: source.except(:sent_at))), stuck.input_digest
    @agent.conversation.submissions.where(id: stuck).update_all(input_digest: Agent::Canonical.digest(input))

    later = concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ], [ "m-2", "Make it Rome." ] ])
    later["status"]["timestamp"] = "2026-11-07T10:04:31.517Z"
    inbox(later)
    2.times { @concourse_agent.sweep }

    assert_equal [ "Book Paris for Friday.", "Make it Rome." ], @submissions.map { words(it.last["content"])[/[^\n]+\z/] }
    assert_match "(10:00Z)", @submissions.first.last["content"], "as first prepared"
    assert_equal [ "m-1", "m-2" ], @agent.peer_tasks.sole.delivered_ids
  end

  test "a message refused as a conflict is passed over, not retried, reported to Rails.error, and the next one in its task still goes" do
    peer_task = @agent.conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound",
      state: "TASK_STATE_SUBMITTED", concourse_agent: @concourse_agent)
    Conversation::Submission.prepare(@agent.conversation, "Other words", request_id: peer_task.request_id_for("m-1"), when_busy: "followUp")
    inbox(concourse_task(messages: [ [ "m-1", "Hello" ], [ "m-2", "Also Saturday" ] ]))

    assert_error_reported(Conversation::Submission::Conflict) { @concourse_agent.sweep }
    @concourse_agent.sweep

    assert_equal [ "Also Saturday" ], @submissions.map { words(it.last["content"])[/[^\n]+\z/] }
    assert_equal [ "m-1", "m-2" ], peer_task.reload.delivered_ids
  end

  test "a refused inbound task reports to Rails.error at once; a sustained sidecar outage reports once after PollingOutage::FOR" do
    inbox(concourse_task(messages: [ [ "m-1", "Hello" ] ]))
    @agent.conversation.define_singleton_method(:receive) { |*, **| raise Conversation::Submission::Refused, "refused" }
    @concourse_agent.agent.association(:conversation).target = @agent.conversation

    assert_error_reported(Conversation::Submission::Refused) { @concourse_agent.sweep }

    @concourse_agent.agent.association(:conversation).reset
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return(status: 503, body: { error: "unavailable" }.to_json)
    previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    freeze_time do
      assert_no_error_reported { @concourse_agent.sweep }
      travel PollingOutage::FOR
      assert_error_reported(DurableAssistants::PiDurable::Client::Error) { @concourse_agent.sweep }
      assert_no_error_reported { @concourse_agent.sweep }
    end
  ensure
    Rails.cache = previous if defined?(previous) && previous
  end

  # Lanyard GlitchTip #2612: a reply to a task the agent sent was submitted, under its own id, before its delivery was
  # kept; when the next read found the task's state moved on, its words (the note on where the task stands) were not
  # those first submitted, so receive raised Conflict. That stopped the task: no later reply, nor its answer, arrived,
  # and every read raised it again. The submission under that id was the delivery.
  test "a reply to a sent task submitted before its delivery was kept counts as delivered; the replies and answer after it still arrive" do
    inbox
    sender = create_conversation(@agent, durable_id: "12")
    peer_task = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9", peer: "acme/travel", direction: "outbound",
      state: "TASK_STATE_WORKING")
    Conversation::Submission.prepare(sender, "Looking now, as first submitted", request_id: peer_task.request_id_for("a-1"), when_busy: "followUp")
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_WORKING", [ "a-1", "Looking now." ], [ "a-2", "Two options found." ]))

    assert_no_error_reported { @concourse_agent.sweep }
    assert_equal [ "Two options found." ], @submissions.map { words(it.last["content"]).lines.last }
    assert_equal [ "a-1", "a-2" ], peer_task.reload.delivered_ids

    # Its answer, too, submitted before its delivery was kept, under another state's words.
    settled = sent_task("TASK_STATE_COMPLETED", [ "a-1", "Looking now." ], [ "a-2", "Two options found." ], [ "a-3", "Booked the 9:40." ])
    Conversation::Submission.prepare(sender, "Booked, as first submitted", request_id: peer_task.request_id_for(settled.dig("status", "timestamp")),
      when_busy: "followUp")
    stub_concourse(:get, "api/tasks/task-9", settled)

    assert_no_error_reported { @concourse_agent.sweep }
    assert_equal 1, @submissions.size, "nothing goes again"
    assert_equal [ "a-1", "a-2", settled.dig("status", "timestamp"), "a-3" ].sort, peer_task.reload.delivered_ids.sort
    assert_no_error_reported { @concourse_agent.sweep }
    assert_equal 1, @submissions.size
  end

  test "a refused outbound follow reports to Rails.error at once, and keeps nothing as delivered" do
    sender = create_conversation(@agent, durable_id: "12")
    peer_task = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    inbox
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_COMPLETED", [ "a-1", "Booked." ]))

    Conversation.class_eval do
      alias_method :__orig_receive_for_test, :receive
      define_method(:receive) { |*, **| raise Conversation::Submission::Refused, "refused" }
    end
    assert_error_reported(Conversation::Submission::Refused) { @concourse_agent.sweep }
    assert_empty peer_task.reload.delivered_ids, "refused, the reply and the answer are read again next time"
  ensure
    if Conversation.method_defined?(:__orig_receive_for_test)
      Conversation.class_eval do
        alias_method :receive, :__orig_receive_for_test
        remove_method :__orig_receive_for_test
      end
    end
  end

  # Lanyard GlitchTip #2612: the sweep kept a sent task's end before its conversation took the answer, so a
  # refusal or an error then left it ended, out of the sweep for good, its answer never arriving. Until the answer
  # is delivered, the task stays open; the next sweep brings it, then ends it.
  [ [ Conversation::Submission::Refused, "refused" ], [ RuntimeError, "the sidecar went away" ] ].each do |error, words|
    test "a sent task whose answer fails to arrive (#{error.name}) stays open; the next sweep brings the answer, then ends it" do
      sender = create_conversation(@agent, durable_id: "12")
      peer_task = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9", peer: "acme/travel", direction: "outbound",
        state: "TASK_STATE_WORKING", notes_followed: true)
      inbox
      done = sent_task("TASK_STATE_COMPLETED", [ "a-1", "Booked the 9:40." ])
      stub_concourse(:get, "api/tasks/task-9", done)

      failing_receive(error, words) do
        if error <= Conversation::Submission::Refused
          assert_error_reported(error) { @concourse_agent.sweep }
        else
          assert_raises(error) { @concourse_agent.sweep }
        end
      end

      assert_equal "TASK_STATE_WORKING", peer_task.reload.state, "not ended before its answer arrives"
      assert_includes @concourse_agent.tasks.outbound.open, peer_task
      assert_empty @submissions

      @concourse_agent.sweep

      assert_match(/Booked the 9:40\.\z/, words(@submissions.sole.last["content"]))
      assert_match "It is settled: TASK_STATE_COMPLETED.", @submissions.sole.last["content"]
      assert_equal "TASK_STATE_COMPLETED", peer_task.reload.state
      assert_includes peer_task.delivered_ids, done.dig("status", "timestamp")
      assert_not_includes @concourse_agent.tasks.outbound.open, peer_task

      @concourse_agent.sweep
      assert_equal 1, @submissions.size, "once ended, the sweep passes it over"
    end
  end

  test "a sent task whose question fails to arrive keeps its state, as a question isn't an end, and the next sweep brings it" do
    sender = create_conversation(@agent, durable_id: "12")
    peer_task = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9", peer: "acme/travel", direction: "outbound",
      state: "TASK_STATE_WORKING", notes_followed: true)
    inbox
    stub_concourse(:get, "api/tasks/task-9", sent_task("TASK_STATE_INPUT_REQUIRED", [ "a-1", "Window or aisle?" ]))

    failing_receive(Conversation::Submission::Refused, "refused") do
      assert_error_reported(Conversation::Submission::Refused) { @concourse_agent.sweep }
    end
    assert_equal "TASK_STATE_INPUT_REQUIRED", peer_task.reload.state

    @concourse_agent.sweep
    assert_match(/Window or aisle\?\z/, words(@submissions.sole.last["content"]))
  end

  # The one-time pass for the sent tasks ended before their answers arrived (#follow, GlitchTip #2612): each named
  # one is read again; an answer not yet delivered goes now, and one delivered sends nothing again.
  test "following named sent tasks again brings an answer that never arrived, and sends nothing again for one that did" do
    sender = create_conversation(@agent, durable_id: "12")
    lost = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9", peer: "acme/travel", direction: "outbound",
      state: "TASK_STATE_COMPLETED", notes_followed: true)
    done = sent_task("TASK_STATE_COMPLETED", [ "a-1", "Booked the 9:40." ])
    stub_concourse(:get, "api/tasks/task-9", done)
    arrived_task = sent_task("TASK_STATE_FAILED", [ "b-1", "No seats." ], id: "task-8")
    arrived = sender.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-8", peer: "acme/travel", direction: "outbound",
      state: "TASK_STATE_FAILED", notes_followed: true, delivered_ids: [ "b-1", arrived_task.dig("status", "timestamp") ])
    stub_concourse(:get, "api/tasks/task-8", arrived_task)

    followed = @concourse_agent.follow_again(%w[ task-9 task-8 task-unknown ])

    assert_equal [ lost, arrived ].sort_by(&:id), followed.sort_by(&:id), "only its own sent tasks, by their ids"
    assert_match(/Booked the 9:40\.\z/, words(@submissions.sole.last["content"]))
    assert_includes lost.reload.delivered_ids, done.dig("status", "timestamp")
    assert_equal "TASK_STATE_COMPLETED", lost.state

    @concourse_agent.follow_again(%w[ task-9 task-8 ])
    assert_equal 1, @submissions.size, "nothing goes twice"
  end

  test "a failed stop_pushing reports to Rails.error" do
    @concourse_agent.update!(push_token: "push-token-1")
    stub_request(:delete, "#{ORIGIN}/api/push_config").to_return(status: 503, body: { error: "unavailable" }.to_json)

    assert_error_reported(DurableAssistants::Concourse::Client::Error) { @concourse_agent.stop_pushing }
  end

  test "after a gap Concourse no longer keeps, the cursor jumps to what it keeps and the inbox is swept now" do
    stub_concourse(:get, "api/events?limit=100&wait=25", { error: "cursor_expired", oldest: 9 }, status: 410)
    stub_concourse(:get, "api/events?after=0&limit=1&wait=0", { events: [], cursor: 0, more: true, oldest: 9 })
    ack = acknowledge(8)

    @concourse_agent.listen

    assert_requested ack
    assert_enqueued_with(job: ConcourseSweepJob, args: [ @concourse_agent ])
  end

  test "a task from before networks keeps its request id, so nothing goes twice across the deploy; a new task is tagged and adds its identity" do
    old = @agent.conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED", delivered_ids: [ "m-1" ])
    inbox(concourse_task(messages: [ [ "m-1", "Hello" ], [ "m-2", "Also Saturday" ] ]), concourse_task(id: "task-2", messages: [ [ "m-3", "New" ] ]))

    @concourse_agent.sweep

    assert_nil old.reload.concourse_agent_id
    assert_equal "concourse:#{Digest::SHA256.hexdigest("task-1\nm-2")}", @submissions.first.last["requestId"], "as before networks"
    tagged = @agent.peer_tasks.find_by!(task_id: "task-2")
    assert_equal @concourse_agent, tagged.concourse_agent
    assert_equal "concourse:#{Digest::SHA256.hexdigest("#{@concourse_agent.id}\ntask-2\nm-3")}", @submissions.last.last["requestId"]
  end

  test "each network reads and follows only its own tasks; mail says which network it came on" do
    second = create_second_network(@agent)
    stub_request(:get, "#{ORIGIN}/agents/8/tasks?pageSize=50").with(headers: { "Authorization" => "Bearer #{SECOND_TOKEN}" })
      .to_return(body: { tasks: [ concourse_task(id: "task-5", caller: "example/friend", messages: [ [ "m-5", "From the other side" ] ]) ], blockedTasks: [], nextPageToken: "" }.to_json)
    inbox
    @agent.conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    @agent.conversation.peer_tasks.create!(task_id: "task-8", peer: "example/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED", concourse_agent: second)
    first_reads = stub_concourse(:get, "api/tasks/task-9", concourse_task(id: "task-9"))
    second_reads = stub_request(:get, "#{ORIGIN}/api/tasks/task-8").with(headers: { "Authorization" => "Bearer #{SECOND_TOKEN}" })
      .to_return(body: concourse_task(id: "task-8").to_json)

    second.sweep

    assert_equal second, @agent.peer_tasks.find_by!(task_id: "task-5").concourse_agent
    assert_match(/\A\[Concourse mail from example\/friend, task task-5, on network example\./, @submissions.sole.last["content"])
    assert_requested second_reads, times: 1
    assert_not_requested first_reads

    @concourse_agent.sweep
    assert_requested first_reads, times: 1
    assert_requested second_reads, times: 1 # the first network leaves the second one's task alone
  end

  test "disconnecting the first network keeps its tasks with it; the next becomes first for new work only" do
    second = create_second_network(@agent)
    stub_request(:post, "#{ORIGIN}/connect/revoke").to_return(status: 204)
    old = @agent.conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")
    theirs = @agent.conversation.peer_tasks.create!(task_id: "task-2", peer: "example/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED", concourse_agent: second)
    gone = @concourse_agent.id

    @concourse_agent.disconnect

    assert_equal [ gone, nil ], [ old.reload.concourse_agent_id, old.channel ], "kept with its network, never moved to the next"
    assert_equal second, @agent.reload.concourse_agent
    assert_equal second, theirs.reload.channel
    assert_equal [ theirs ], second.tasks.to_a
  end

  test "disconnecting a later network leaves the first one's tasks from before networks alone" do
    second = create_second_network(@agent)
    stub_request(:post, "#{ORIGIN}/connect/revoke").to_return(status: 204)
    old = @agent.conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")

    second.disconnect

    assert_nil old.reload.concourse_agent_id
    assert_equal @concourse_agent, old.channel
  end

  # The out-of-band inbox (#85): a peer's mail waits for the agent to finish,
  # or to take it in sooner; one that opens with "stop" or "urgent" can't wait.
  test "a peer's message waits in the inbox while the agent works; one that says stop steers" do
    task = concourse_task(messages: [ [ "m-1", "Book Paris for Friday." ], [ "m-2", "Stop, wrong city: Rome." ], [ "m-3", "URGENT: the fare ends today." ] ])
    stub_concourse(:get, "api/tasks/task-1", task)
    acknowledge(6)
    listen_once(event(4, "task-1"), event(5, "task-1"), event(6, "task-1"))

    assert_equal [ "followUp", "steer", "steer" ], @submissions.map { it.last["whenBusy"] }
    assert_no_match "If this arrived while you were working", @submissions.first.last["content"]
  end

  test "time_of parses ISO timestamps, returns nil on invalid values, and lets unexpected errors raise" do
    assert_nil @concourse_agent.send(:time_of, "not-a-time")
    assert_equal Time.utc(2026, 12, 12, 10, 0, 0), @concourse_agent.send(:time_of, "2026-12-12T10:00:00Z")

    orig = Time.method(:iso8601)
    Time.define_singleton_method(:iso8601) { |*| raise RuntimeError, "clock bug" }
    error = assert_raises(RuntimeError) { @concourse_agent.send(:time_of, "2026-12-12T10:00:00Z") }
    assert_equal "clock bug", error.message
  ensure
    Time.define_singleton_method(:iso8601, orig) if orig
  end

  test "check reports Concourse client errors while recording check_error and returning false" do
    stub_concourse(:get, "api/identity", { error: "unavailable" }, status: 503)

    report = assert_error_reported(DurableAssistants::Concourse::Client::Error) do
      assert_equal false, @concourse_agent.check
    end

    assert report.handled?
    assert_equal 503, report.error.status
    assert_equal({ concourse_agent_id: @concourse_agent.id, agent_id: @agent.id }, report.context.slice(:concourse_agent_id, :agent_id))
    assert_equal "Concourse answered 503.", @concourse_agent.reload.check_error
  end

  private
    # The test environment's cache keeps nothing; production's does.
    def with_cache
      previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = previous
    end

    def event(id, task_id, type: "message", delivery: "queue")
      { "id" => id, "type" => type, "task_id" => task_id, "delivery" => (delivery if type == "message") }.compact
    end

    # One poll that answers with these events, after which the listen is over.
    def listen_once(*events)
      stub_request(:get, "#{ORIGIN}/api/events?limit=100&wait=25").to_return do
        travel ConcourseAgent::LISTEN_FOR + 1.second
        { status: 200, body: { events: events, cursor: events.last&.dig("id") || 0, more: false, oldest: 1 }.to_json }
      end
      @concourse_agent.listen
      travel_back
    end

    def acknowledge(cursor)
      stub_request(:put, "#{ORIGIN}/api/events/cursor").with(body: { cursor: cursor }.to_json).to_return(status: 204)
    end

    # A task this agent sent, as Concourse v3 serves it (A2A::Serializer#task):
    # the history holds every message of the task, the sender's and the
    # peer's, oldest first, and status.message repeats the peer's newest.
    def sent_task(state, *notes, id: "task-9")
      task = concourse_task(id: id, state: state, caller: "acme/assistant", messages: [ [ "m-1", "Find me a flight to Rome." ] ])
      notes.each do |note_id, text|
        task["history"] << { "messageId" => note_id, "contextId" => "ctx-1", "taskId" => id, "role" => "ROLE_AGENT",
          "parts" => (text ? [ { "text" => text } ] : []) }
      end
      task["status"]["message"] = task["history"].last if notes.any?
      task
    end

    # Conversation#receive refuses or fails for the block, as a refused or failed send to the sidecar would.
    def failing_receive(error, words)
      Conversation.class_eval do
        alias_method :__receive_before_failing, :receive
        define_method(:receive) { |*, **| raise error, words }
      end
      yield
    ensure
      Conversation.class_eval do
        alias_method :receive, :__receive_before_failing
        remove_method :__receive_before_failing
      end
    end

    def inbox(*tasks)
      stub_concourse(:get, "agents/7/tasks?pageSize=50", { tasks: tasks, blockedTasks: [], nextPageToken: "" })
    end

    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
end

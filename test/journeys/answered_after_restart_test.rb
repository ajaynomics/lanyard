require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# Journey 1 across an agent restart: a text that comes while the agent's
# server is down, for longer than the text's own retries, is not left behind.
# Its send was stamped for the thread (durable_id) but never accepted; once
# the server is back, the minute's sweep (ConversationRecoveryJob) sends it
# again under its own request id, which the sidecar admits once, and she is
# answered, once. (Lanyard, submission 84431: sent during the 08:50-08:58Z
# restart, never accepted, while 12 later sends were.)
class AnsweredAfterRestartTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup do
    start_journey
    @down = false
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do |request|
      next { status: 503, body: { error: "agent_unavailable" }.to_json } if @down
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: @submissions.size, status: "queued" }.to_json }
    end
  end
  teardown { end_journey }

  test "a text sent while the agent restarts is accepted and answered once it is back, never left behind" do
    @down = true
    asked = (9000 + @listed.size).to_s
    owner_texts("What's on Thursday?")
    # Her text's job tries its last time and gives up, the restart still going.
    assert_raises(DurableAssistants::PiDurable::Client::Error) { perform_enqueued_jobs(only: TextReceiveJob) }
    assert_empty enqueued_jobs.select { it["job_class"] == "TextReceiveJob" }, "no try of her text is left"
    sent = @conversation.submissions.sole
    assert_equal [ "12", nil ], [ sent.durable_id, sent.accepted_at ], "stamped for the thread, never accepted, as 84431"
    assert_empty @submissions

    @down = false
    ConversationRecoveryJob.perform_now
    assert sent.reload.accepted_at, "accepted once the agent is back"
    assert_includes thread_words.sole, "What's on Thursday?"

    run_ends(asked, "Lunch with Sam at noon.")
    assert_equal [ "Lunch with Sam at noon." ], texts_to_owner

    travel(1.minute) { ConversationRecoveryJob.perform_now }
    assert_equal 1, @submissions.size, "sent once"
    assert_equal [ "Lunch with Sam at noon." ], texts_to_owner, "answered once"
  end

  # A message typed in the app is the one kind with no "Sent <time>." of its own
  # (every channel's has it, Conversation.received). Resent 40 minutes late by
  # the sweep, it must say when she wrote it, so the agent sees it is late.
  test "a typed message left behind 40 minutes is resent with its original time in the text the agent sees" do
    @agent.update!(time_zone: "Pacific Time (US & Canada)")
    written = Time.utc(2026, 12, 7, 13, 5) # 05:05 in Vancouver
    @down = true
    travel_to(written) do
      assert_raises(DurableAssistants::PiDurable::Client::Error) { @conversation.submit("Book the 9:00 train", request_id: "web-1", typed: true) }
    end
    @down = false
    travel_to(written + 40.minutes) { ConversationRecoveryJob.perform_now }

    assert @conversation.submissions.sole.accepted_at
    assert_includes thread_words.sole, "Book the 9:00 train"
    assert_includes thread_words.sole, "Sent 2026-12-07 05:05 PST (13:05Z).", "the time she wrote it, not the time it went"
    assert_not_includes Message.without_notices(thread_words.sole), "Sent 2026", "the thread shows her words alone"
  end

  test "within the hour, never a call's, not one its computer's release will send, nor one stopped before it went" do
    left_behind_text
    # A call can never be sent later (Submission#deliver_incoming).
    call = stamped("phone-1", context: { "phone" => true })
    # Its computer's release sends it (Computer#release!).
    waiting = stamped("waiting-1", waiting_for_computer: true)
    # Never stamped: stopped before it went (no plan), which has its own way back (Conversation#deliver_held_for_plan).
    stopped = stamped("stopped-1", durable_id: nil)
    @conversation.update!(failure: Conversation::Failure::PLAN_NEEDED)

    travel(59.minutes) { ConversationRecoveryJob.perform_now }
    assert_equal 1, @submissions.size, "her text goes within the hour"
    assert_nil call.reload.accepted_at, "never a call's"
    assert_nil waiting.reload.accepted_at
    assert_nil stopped.reload.accepted_at, "never one stopped before it went"
  end

  # Held while its agent is paused, the resume sends it.
  test "not one held or refused while its agent is paused" do
    other = create_conversation(@agent)
    other.agent.update!(paused_at: 1.minute.ago)
    held = other.submissions.create!(request_id: "held-1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      payload: { requestId: "held-1", content: "Hi", whenBusy: "steer" }.to_json, context: {})

    # A paused agent's branch thread doesn't hold: its send was refused (Submission::Paused).
    branch = other.agent.conversations.create!(parent: other, root: other, request_id: "b-1")
    refused = branch.submissions.create!(request_id: "branch-1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      payload: { requestId: "branch-1", content: "Hi", whenBusy: "steer" }.to_json, context: {})

    travel(5.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
    assert_empty @submissions
    assert_nil held.reload.accepted_at
    travel(61.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
    assert_nil held.reload.answered_back_at
    assert_nil refused.reload.answered_back_at
  end

  # The thread's mark goes when a later reply comes (Conversation#recover_by);
  # the send stopped at the ceiling is still not sent late, nor told as failed.
  test "one stopped at the month's ceiling is never sent late, though the month turns and a later reply clears the thread's mark" do
    @agent.workspace.update!(self_serve: true)
    month_end = Time.utc(2026, 12, 31, 23, 58)
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      travel_to(month_end) do
        @agent.workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: Agent::BASIC_MODEL, total_tokens: 1, cost: BigDecimal("20"))
        @conversation.submit("Book the 9:00 train", request_id: "web-1", typed: true)
      end
      stopped = @conversation.submissions.sole
      assert_equal [ Conversation::Failure::MONTHLY_LIMIT, nil ], [ @conversation.reload.failure, stopped.durable_id ]

      @conversation.update!(failure: nil) # a later message, in the new month, ran and was answered
      travel_to(month_end + 5.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
      travel_to(month_end + 61.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
      assert_empty @submissions, "never sent late"
      assert_nil stopped.reload.answered_back_at
    end
  end

  # Saved under the ceiling, its process ended, and the spend recorded after
  # it went over: not kept back, since the ceiling stood under when it was
  # saved. Each minute's try stops it again; past the hour it is given up and
  # told as failed. It is never sent.
  test "one saved under the ceiling, with spend recorded after it, is stopped, then given up after the hour" do
    @agent.workspace.update!(self_serve: true)
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      cut_off("Book the 9:00 train", "web-1")
      sent = @conversation.submissions.sole
      travel(1.second) do
        @agent.workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: Agent::BASIC_MODEL, total_tokens: 1, cost: BigDecimal("20"))
      end

      travel(5.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
      assert_equal Conversation::Failure::MONTHLY_LIMIT, @conversation.reload.failure
      travel(61.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
      assert_empty @submissions, "never sent"
      assert sent.reload.given_up_at, "given up after the hour"
      assert_nil sent.answered_back_at, "typed in the app: no one to answer"
    end
  end

  # Its thread can't be made in the sidecar as this one (Conversation#admit!
  # finds another of the agent's threads has its id): reported once, and the
  # send given up, said under itself, not tried each minute for the hour.
  test "a send whose thread can't be admitted is reported once and given up where she sees it" do
    thread = @agent.conversations.create!(parent: @conversation, root: @conversation, request_id: "b-2")
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: "12" }.to_json)
    sent = Conversation::Submission.prepare(thread, "Book the 9:00 train", request_id: "web-2", when_busy: "steer", author: { userId: @owner.id.to_s })

    streams = []
    reports = capture_error_reports(Conversation::Mismatch) do
      streams = capture_turbo_stream_broadcasts(thread) do
        travel(2.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
        travel(3.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
      end
    end
    assert_equal 1, reports.size, "reported once"
    assert sent.reload.failed_at, "said under it as not sent"
    unsent = streams.find { it["target"] == "unsent_conversation_#{thread.id}" }
    assert unsent, "the thread is told at once"
    assert_includes unsent.to_html, "Book the 9:00 train"
    assert sent.given_up_at, "given up: the sweep tries it no more"
    assert_nil sent.answered_back_at
    assert_empty @submissions
  end

  # Saved, and the process ended before its send was stamped for the thread
  # (a deploy between Submission.prepare and #deliver): the sweep sends it,
  # once, under its own request id.
  test "a send saved but cut off before it went is sent by the sweep, once" do
    written = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(written) { cut_off("Book the 9:00 train", "web-1") }
    sent = @conversation.submissions.sole
    assert_nil sent.durable_id

    travel_to(written + 2.minutes) { ConversationRecoveryJob.perform_now }
    assert sent.reload.accepted_at
    assert_equal [ "Book the 9:00 train" ], thread_words.map { Message.without_notices(it) }
    travel_to(written + 3.minutes) { ConversationRecoveryJob.perform_now }
    assert_equal 1, @submissions.size, "sent once"
  end

  # Lanyard has unstamped sends from weeks ago: the sweep must never replay them.
  test "a send saved but cut off weeks ago is left alone: not sent, and nothing said" do
    written = Time.utc(2026, 11, 24, 9, 0, 0)
    travel_to(written) { cut_off("Book the 9:00 train", "web-1") }

    travel_to(written + 3.weeks) { ConversationRecoveryJob.perform_now; settle_jobs }
    assert_empty @submissions, "never sent weeks late"
    sent = @conversation.submissions.sole
    assert_nil sent.accepted_at
    assert_nil sent.answered_back_at
  end

  # The sweep never races a send still on its way: one saved this minute is its sender's to send.
  test "a send saved a moment ago is left to its sender" do
    written = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(written) { cut_off("Book the 9:00 train", "web-1") }
    travel_to(written + 10.seconds) { ConversationRecoveryJob.perform_now }
    assert_empty @submissions

    travel_to(written + 15.seconds) { @conversation.submissions.sole.deliver }
    travel_to(written + 2.minutes) { ConversationRecoveryJob.perform_now }
    assert_equal 1, @submissions.size, "sent once, by its sender"
  end

  # A replay of the same request id with other words is refused (Conflict) and
  # passed over by its channel (ConcourseAgent#follow); the words first saved
  # still go, as the sweep's.
  test "a send passed over for a replay with other words still goes as first saved" do
    written = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(written) { cut_off("Still working on it", "concourse-1") }
    travel_to(written + 1.minute) do
      assert_raises(Conversation::Submission::Conflict) { cut_off("The task has moved on", "concourse-1") }
    end

    travel_to(written + 2.minutes) { ConversationRecoveryJob.perform_now }
    assert_equal [ "Still working on it" ], thread_words.map { Message.without_notices(it) }
    travel_to(written + 3.minutes) { ConversationRecoveryJob.perform_now }
    assert_equal 1, @submissions.size
  end

  # Down for over the hour: her text is not sent late; she is told it failed, once, never silence.
  test "past the hour it is not sent, and she is texted the error line once" do
    left_behind_text
    @down = true
    travel(30.minutes) { ConversationRecoveryJob.perform_now }
    @down = false
    travel(61.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
    travel(62.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }

    assert_empty @submissions, "never sent late"
    assert_nil @conversation.submissions.sole.accepted_at
    assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_to_owner, "told once"
  end

  # Those left behind before this (Lanyard's 73 since Dec 1): days old, neither sent nor answered now.
  test "one left behind long before is left alone: not sent, and nothing said" do
    left_behind_text
    travel(3.days) { ConversationRecoveryJob.perform_now; settle_jobs }
    assert_empty @submissions
    assert_empty texts_to_owner
  end

  test "a permanent ImagesRefused refusal settles immediately under travel_to without retrying for RESEND_FOR" do
    sent_at = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(sent_at) { left_behind_text }
    refused_calls = 0
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do
      refused_calls += 1
      { status: 422, body: { error: "images_unsupported" }.to_json }
    end

    travel_to(sent_at + 2.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_to_owner
      assert @conversation.submissions.sole.answered_back_at.present?
      assert_equal 1, refused_calls
    end

    travel_to(sent_at + 3.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_equal 1, refused_calls
    end

    travel_to(sent_at + Conversation::Submission::RESEND_FOR + 1.minute) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_to_owner
    end
  end

  # Typed in the app, it has no sender to answer: given up (given_up_at), never
  # marked answered, so the day's texts (Tool::SendText.sent_today) count only
  # those that were.
  test "a refused app-typed send is given up once, not tried again, and never counted as an answer" do
    sent_at = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(sent_at) { cut_off("Book the 9:00 train", "web-1") }
    refused = 0
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do
      refused += 1
      { status: 409, body: { error: "request_conflict" }.to_json }
    end

    travel_to(sent_at + 2.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }
    travel_to(sent_at + 3.minutes) { ConversationRecoveryJob.perform_now; settle_jobs }

    sent = @conversation.submissions.sole
    assert_equal 1, refused, "tried once"
    assert_equal sent_at + 2.minutes, sent.given_up_at
    assert_nil sent.answered_back_at
    travel_to(sent_at + 3.minutes) { assert_equal 0, Tool::SendText.sent_today(@agent) }
  end

  # A conflict means the sidecar holds that request id already, with other words: what she sent may well have
  # reached the agent then, so she is not texted that it couldn't finish (Lanyard, GlitchTip 2544).
  test "a permanent Conflict refusal settles immediately, telling no one, and an in-app ImagesRefused does not error or retry" do
    sent_at = Time.utc(2026, 12, 12, 9, 0, 0)
    travel_to(sent_at) { left_behind_text }
    conflict_calls = 0
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do
      conflict_calls += 1
      { status: 409, body: { error: "request_conflict" }.to_json }
    end

    travel_to(sent_at + 2.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_empty texts_to_owner, "never told to send again what the sidecar has"
      refused = @conversation.submissions.find_by!(request_id: "text:#{@agent.id}:9000")
      assert_equal sent_at + 2.minutes, refused.given_up_at
      assert_nil refused.answered_back_at
      assert_equal 1, conflict_calls
    end

    travel_to(sent_at + 3.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_equal 1, conflict_calls
    end

    travel_to(sent_at) do
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
        .to_return(status: 503, body: { error: "agent_unavailable" }.to_json)
      assert_raises(DurableAssistants::PiDurable::Client::Error) { @conversation.submit("Look", request_id: "web-pic", typed: true) }
    end
    in_app = @conversation.submissions.find_by!(request_id: "web-pic")
    images_calls = 0
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do
      images_calls += 1
      { status: 422, body: { error: "images_unsupported" }.to_json }
    end

    travel_to(sent_at + 2.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_nil Conversation::Submission.find_by(id: in_app.id)
      assert_equal 1, images_calls
    end

    travel_to(sent_at + 3.minutes) do
      ConversationRecoveryJob.perform_now
      settle_jobs
      assert_equal 1, images_calls
    end
  end

  private
    # Her text comes while the agent's server is down, and its job's last try gives up.
    def left_behind_text
      @down = true
      owner_texts("What's on Thursday?")
      assert_raises(DurableAssistants::PiDurable::Client::Error) { perform_enqueued_jobs(only: TextReceiveJob) }
      @down = false
    end

    # What Conversation#submit saves before it sends; the send never comes.
    def cut_off(words, request_id)
      Conversation::Submission.prepare(@conversation, words, request_id: request_id, when_busy: "steer", author: { userId: @owner.id.to_s })
    end

    def stamped(request_id, context: {}, durable_id: "12", **attributes)
      @conversation.submissions.create!(request_id: request_id, input_digest: "d", payload_digest: "d", definition_digest: "d",
        payload: { requestId: request_id, content: "Hi", whenBusy: "steer" }.to_json, context: context, durable_id: durable_id, **attributes)
    end
end

require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The safety net under a turn that stops moving (pi#11892 was one): the
# sidecar says `stalled` when a run's tasks are there and none runs or sleeps.
class ConversationRecoveryTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @conversation = create_conversation(create_user.agents.sole)
    @conversation.update!(status: "running", execution_status: "running")
    @state = { status: "stalled" }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return { { body: @state.to_json } }
    # A run the sweep finds ended has its entries taken before it settles.
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    # The stall is the run's fault: what waits behind it keeps its turn, so
    # a queued email starts the next one (agent/test/advanced.test.mjs, Stop).
    @cancel = stub_request(:post, "#{SIDECAR}/v1/conversations/12/cancellations")
      .with { |request| JSON.parse(request.body)["preserveQueue"] == true }.to_return(body: { cancelled: true }.to_json)
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a run stalled past the limit is ended and says why; a moment of it is left alone" do
    started = Time.current.change(usec: 0)
    travel_to(started) { ConversationRecoveryJob.perform_now }
    assert_equal "running", @conversation.reload.status
    assert_not_requested @cancel

    travel_to(started + Conversation::STALL_LIMIT - 1.second) do
      ConversationRecoveryJob.perform_now
      assert_not_requested @cancel
    end
    travel_to(started + Conversation::STALL_LIMIT + 1.second) do
      ConversationRecoveryJob.perform_now
    end

    assert_requested @cancel, times: 1
    assert_equal [ "error", "stalled", nil ], @conversation.reload.values_at(:status, :failure, :stalled_at)
    assert_match "stopped making progress", ApplicationController.helpers.failure_text(@conversation.failure)
    @conversation.receive_frame(seq: 9, busy: false, tail: "", failure: "aborted")
    assert_equal "stalled", @conversation.reload.failure, "the sidecar's own word for it doesn't hide why"
  end

  # The gap under the stall net: a sidecar that says "running" with a task
  # active, and never moves, is never `stalled`. Past Conversation::QUIET_LIMIT
  # (12 minutes) with no frame or entry since, nothing is still coming: Rails
  # ends it and says why. (From 3d388f70, at the 12-minute limit.)
  test "a run that says running but shows nothing past the model's silence limit is ended with a line" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { ConversationRecoveryJob.perform_now }
    travel_to(started + 11.minutes) do
      ConversationRecoveryJob.perform_now
      assert_equal "running", @conversation.reload.status
      assert_not_requested @cancel
    end
    travel_to(started + 12.minutes + 1.second) do
      ConversationRecoveryJob.perform_now
    end

    assert_requested @cancel, times: 1
    assert_equal "error", @conversation.reload.status
    assert @conversation.failure.present?
    assert ApplicationController.helpers.failure_text(@conversation.failure).present?
  end

  # The quiet clock (stalled_at, Conversation::QUIET_LIMIT): a run the sidecar
  # calls running that shows nothing, no frame and no entry, for 12 minutes.
  # Literal minutes, so a changed limit fails.
  test "a running turn from a text that shows nothing for over 12 minutes is cancelled, and the error line is texted once" do
    started = Time.current.change(usec: 0)
    texts = texted_in
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + 12.minutes - 1.second) { sweep }
    assert_not_requested @cancel # not before 12 minutes
    travel_to(started + 12.minutes + 1.second) { sweep }
    travel_to(started + 20.minutes) { sweep }

    assert_requested @cancel, times: 1
    assert_equal [ "error", "stalled" ], @conversation.reload.values_at(:status, :failure)
    assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_in(texts), "once"
  end

  test "a frame at 11 minutes starts the clock over: no cancel at 13" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + 11.minutes) { @conversation.reload.receive_frame(seq: 3, busy: true, tail: "Thinking", failure: nil) }
    travel_to(started + 13.minutes) { sweep }
    assert_not_requested @cancel
    # The clock runs again from the sweep at 13 that found it quiet.
    travel_to(started + 25.minutes - 1.second) { sweep }
    assert_not_requested @cancel
    travel_to(started + 25.minutes + 1.second) { sweep }
    assert_requested @cancel, times: 1
  end

  # A run stuck after a deploy, and
  # each message she sent meanwhile came in a frame that changed only the
  # waiting list, which started the clock over; she waited 19 minutes behind
  # it, 13 messages deep. A message waiting is no move of the run's: the
  # sidecar says so (moved: false), and the clock keeps its start.
  test "a frame that only changes the waiting list doesn't start the clock over" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    [ 3, 7, 11 ].each do |minute|
      travel_to(started + minute.minutes) do
        @conversation.reload.receive_frame(seq: minute, busy: true, tail: "", failure: nil, moved: false,
          queued: [ { "id" => minute.to_s, "mode" => "followUp", "text" => "Are you there?", "pictures" => 0 } ])
      end
    end
    assert_equal started, @conversation.reload.stalled_at
    travel_to(started + 12.minutes) { sweep }
    assert_requested @cancel, times: 1
    assert_equal [ "error", "stalled" ], @conversation.reload.values_at(:status, :failure)
  end

  # The sidecar's own stalled (STALL_LIMIT) is held up the same way no more.
  test "a stalled run's clock keeps its start through a frame that only changes the waiting list" do
    started = Time.current.change(usec: 0)
    travel_to(started) { sweep }
    travel_to(started + 1.minute) { @conversation.reload.receive_frame(seq: 3, busy: true, tail: "", failure: nil, moved: false, queued: []) }
    travel_to(started + Conversation::STALL_LIMIT) { sweep }
    assert_requested @cancel, times: 1
  end

  # A frame from a sidecar from before it said (no moved) starts the clock over, as before.
  test "a frame that doesn't say whether the run moved starts the clock over, as before" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + 11.minutes) { @conversation.reload.receive_frame(seq: 3, busy: true, tail: "", failure: nil, queued: []) }
    travel_to(started + 13.minutes) { sweep }
    assert_not_requested @cancel
  end

  test "an entry at 11 minutes starts the clock over: no cancel at 13" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + 11.minutes) do
      stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
        .to_return(body: { entries: [ { id: "1", entryId: 1, role: "summary", content: "<summary>\nLisbon\n</summary>" } ], cursor: 1, more: false }.to_json)
      @conversation.reload.sync!
    end
    travel_to(started + 13.minutes) { sweep }
    assert_not_requested @cancel
  end

  # The sidecar calling the run running proves nothing moved: the clock keeps its start.
  test "a bare running snapshot doesn't start the clock over" do
    @state = { status: "running" }
    started = Time.current.change(usec: 0)
    travel_to(started) { sweep }
    travel_to(started + 6.minutes) { sweep }
    assert_equal started, @conversation.reload.stalled_at
  end

  # Any status but running stops the clock: a run that waits on a person past
  # the limit and then runs again is not ended, and its clock starts over.
  test "running, then waiting past 12 minutes, then running again: not ended, and the clock starts over" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    @state = { status: "waiting", pendingInputs: [] }
    travel_to(started + 1.minute) { sweep }
    travel_to(started + 13.minutes) { sweep }
    @state = { status: "running" }
    travel_to(started + 14.minutes) { sweep }

    assert_not_requested @cancel
    assert_equal started + 14.minutes, @conversation.reload.stalled_at
  end

  # The limit is reached at exactly 12 minutes, not after it.
  test "quiet for exactly 12 minutes is ended" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + 12.minutes - 1.second) { sweep }
    assert_not_requested @cancel
    travel_to(started + 12.minutes) { sweep }
    assert_requested @cancel, times: 1
  end

  test "a finished turn is left alone, however long ago it finished" do
    started = Time.current.change(usec: 0)
    texts = texted_in
    @conversation.update!(status: "idle", execution_status: "idle")
    @state = { status: "done" }
    travel_to(started) { sweep }
    travel_to(started + 30.minutes) { sweep }
    assert_not_requested @cancel
    assert_equal [ "idle", nil ], @conversation.reload.values_at(:status, :failure)
    assert_empty texts_in(texts)
  end

  # One flat limit: a tool shown in use doesn't hold the clock.
  test "a turn with a tool shown in use is ended past 12 minutes all the same" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    @conversation.receive_frame(seq: 3, busy: true, tail: "", failure: nil, tools: [ { "name" => "bash" } ])
    travel_to(started) { sweep }
    travel_to(started + 12.minutes + 1.second) { sweep }
    assert_requested @cancel, times: 1
  end

  # Moving is a frame or an entry from the run: the sidecar calling it
  # running again proves nothing (the silence clock, above).
  test "a run that moves again starts the clock over, and the sweep settles a lost final frame" do
    ConversationRecoveryJob.perform_now
    assert @conversation.reload.stalled_at

    @state = { status: "running" }
    @conversation.reload.receive_frame(seq: 3, busy: true, tail: "Thinking", failure: nil)
    assert_nil @conversation.reload.stalled_at

    @state = { status: "done" }
    ConversationRecoveryJob.perform_now
    assert_equal "idle", @conversation.reload.status
    assert_not_requested @cancel
  end

  test "a run found ended whose reply can't be taken yet stays as it was, for the next minute's look" do
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(status: 503, body: { error: "unavailable" }.to_json)
    @state = { status: "done" }

    ConversationRecoveryJob.perform_now
    assert_equal %w[ running running ], @conversation.reload.values_at(:status, :execution_status)

    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    ConversationRecoveryJob.perform_now
    assert_equal %w[ idle idle ], @conversation.reload.values_at(:status, :execution_status)
  end

  test "a run Rails can't vouch for is asked about; a card waiting after its run ended asks nothing of the sidecar" do
    @conversation.update!(status: "running", execution_status: "unknown")
    other = create_conversation(create_user(name: "Bo").agents.sole, durable_id: "13")
    other.update!(status: "waiting", execution_status: "idle")
    @state = { status: "done" }

    ConversationRecoveryJob.perform_now

    assert_equal %w[ idle idle ], @conversation.reload.values_at(:status, :execution_status)
    assert_not_requested :get, %r{/v1/conversations/13}
  end

  test "an unreachable sidecar is asked again next minute" do
    @conversation.update!(status: "waiting")
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(status: 503, body: { error: "not_ready" }.to_json)

    assert_nothing_raised { ConversationRecoveryJob.perform_now }
    assert_equal "waiting", @conversation.reload.status
  end

  # Invocation #2350 (campfire_say), live: its turn was cancelled while the post
  # ran, so the sidecar never asked again, and it stayed "running" for days.
  test "an outside call still running after the sidecar's own wait has ended is settled as lost; a slow one is left alone" do
    @conversation.update!(status: "idle", execution_status: "idle")
    abandoned = @conversation.invocations.create!(task_id: "18624", call_id: "toolu_abandoned", tool_name: "campfire_say",
      arguments: { "room" => 1, "text" => "On my way" }, digest: "d", state: "running")
    slow = @conversation.invocations.create!(task_id: "18700", call_id: "toolu_slow", tool_name: "campfire_say",
      arguments: { "room" => 1, "text" => "Still posting" }, digest: "e", state: "running")
    abandoned.update_columns(updated_at: (Invocation::WAIT + 1.minute).ago)
    slow.update_columns(updated_at: 10.minutes.ago)

    log = capture_log { ConversationRecoveryJob.perform_now }

    assert_equal [ "failed", "campfire_say: #{Invocation::LOST}" ], abandoned.reload.values_at(:state, :error)
    assert_match "invocation #{abandoned.id}", log
    assert_no_match "invocation #{slow.id}", log
    assert_equal "running", slow.reload.state
  end

  # A call may succeed in Rails while the sidecar still holds its wait.
  # The sweep rings the wait's doorbell, logs it and asks again next minute.
  test "a wait the sidecar still holds for a call Rails has answered is rung and logged, and the run is asked about again" do
    answered = @conversation.invocations.create!(task_id: "task-answered", call_id: "call-answered", tool_name: "concourse_get",
      arguments: { "task" => "t1" }, digest: "d", state: "succeeded", result: { "state" => "TASK_STATE_COMPLETED" })
    @state = { status: "waiting", pendingInputs: [ { id: "person:task-answered:call-answered", kind: "person", expiresAt: 1.day.from_now.to_i * 1000 } ] }
    @ring = stub_request(:post, "#{SIDECAR}/v1/conversations/12/wakes").with(body: hash_including(key: "task-answered:call-answered"))
      .to_return(body: { rung: true }.to_json)

    log = capture_log { perform_enqueued_jobs { ConversationRecoveryJob.perform_now } }

    assert_requested @ring, times: 1
    assert_match "invocation #{answered.id}", log
    assert_equal %w[ running unknown ], @conversation.reload.values_at(:status, :execution_status), "no typing dots while Rails asks again"
    assert_not_equal "running", @conversation.shown_status

    @state = { status: "done", pendingInputs: [] }
    ConversationRecoveryJob.perform_now
    assert_equal %w[ idle idle ], @conversation.reload.values_at(:status, :execution_status)
  end

  test "a mismatch in recovery reports to Rails.error at once; a sustained sidecar outage reports once after PollingOutage::FOR" do
    @conversation.update!(status: "running", execution_status: "running")
    Conversation.class_eval do
      alias_method :__orig_refresh_status_for_test, :refresh_status!
      define_method(:refresh_status!) { raise Conversation::Mismatch }
    end
    assert_error_reported(Conversation::Mismatch) { ConversationRecoveryJob.perform_now }
    Conversation.class_eval do
      alias_method :refresh_status!, :__orig_refresh_status_for_test
      remove_method :__orig_refresh_status_for_test
    end

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(status: 503, body: { error: "unavailable" }.to_json)
    previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    freeze_time do
      assert_no_error_reported { ConversationRecoveryJob.perform_now }
      travel PollingOutage::FOR
      assert_error_reported(DurableAssistants::PiDurable::Client::Error) { ConversationRecoveryJob.perform_now }
      assert_no_error_reported { ConversationRecoveryJob.perform_now }
    end
  ensure
    if Conversation.method_defined?(:__orig_refresh_status_for_test)
      Conversation.class_eval do
        alias_method :refresh_status!, :__orig_refresh_status_for_test
        remove_method :__orig_refresh_status_for_test
      end
    end
    Rails.cache = previous if defined?(previous) && previous
  end

  test "a mismatch or sustained sidecar outage on computer-unavailable recovery is loud" do
    @conversation.update!(execution_status: "error", status: "error", failure: "computer_unavailable", computer_retries: 0)
    Conversation.class_eval do
      alias_method :__orig_refresh_status_for_test, :refresh_status!
      define_method(:refresh_status!) { raise Conversation::Mismatch }
    end
    assert_error_reported(Conversation::Mismatch) { ConversationRecoveryJob.perform_now }
    Conversation.class_eval do
      alias_method :refresh_status!, :__orig_refresh_status_for_test
      remove_method :__orig_refresh_status_for_test
    end

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(status: 503, body: { error: "unavailable" }.to_json)
    previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    freeze_time do
      assert_no_error_reported { ConversationRecoveryJob.perform_now }
      travel PollingOutage::FOR
      assert_error_reported(DurableAssistants::PiDurable::Client::Error) { ConversationRecoveryJob.perform_now }
      assert_no_error_reported { ConversationRecoveryJob.perform_now }
    end
  ensure
    if Conversation.method_defined?(:__orig_refresh_status_for_test)
      Conversation.class_eval do
        alias_method :refresh_status!, :__orig_refresh_status_for_test
        remove_method :__orig_refresh_status_for_test
      end
    end
    Rails.cache = previous if defined?(previous) && previous
  end

  test "a mismatch or sustained sidecar outage on left-behind submission recovery is loud" do
    previous = nil
    @conversation.update!(status: "idle", execution_status: "idle")
    with_setting(:pi_durable, :anthropic_api_key, "sk-ant-test") do
      submission = Conversation::Submission.prepare(@conversation, "Still waiting", request_id: "left-behind-1", when_busy: "steer")
      submission.update!(durable_id: @conversation.durable_id)

      Conversation::Submission.class_eval do
        alias_method :__orig_deliver_for_test, :deliver
        define_method(:deliver) { |**| raise Conversation::Mismatch }
      end
      report = assert_error_reported(Conversation::Mismatch) { ConversationRecoveryJob.perform_now }
      assert report.handled
      assert_equal @conversation.id, report.context[:conversation_id]
      assert_equal submission.id, report.context[:submission_id]

      Conversation::Submission.class_eval do
        alias_method :deliver, :__orig_deliver_for_test
        remove_method :__orig_deliver_for_test
      end

      # Given up after its mismatch (Submission#mismatched): another send, left behind in an outage.
      assert submission.reload.given_up_at
      assert_nil submission.answered_back_at
      Conversation::Submission.prepare(@conversation, "Still waiting", request_id: "left-behind-2", when_busy: "steer").update!(durable_id: @conversation.durable_id)
      stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 503, body: { error: "unavailable" }.to_json)
      previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
      freeze_time do
        assert_no_error_reported { ConversationRecoveryJob.perform_now }
        travel PollingOutage::FOR
        assert_error_reported(DurableAssistants::PiDurable::Client::Error) { ConversationRecoveryJob.perform_now }
        assert_no_error_reported { ConversationRecoveryJob.perform_now }
      end
    end
  ensure
    if Conversation::Submission.method_defined?(:__orig_deliver_for_test)
      Conversation::Submission.class_eval do
        alias_method :deliver, :__orig_deliver_for_test
        remove_method :__orig_deliver_for_test
      end
    end
    Rails.cache = previous if defined?(previous) && previous
  end

  test "a send taken but never acknowledged is acknowledged after a minute, never sent again, and one past the hour is left" do
    @conversation.update!(status: "idle", execution_status: "idle")
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
    taken = Conversation::Submission.prepare(@conversation, "Taken", request_id: "taken-1", when_busy: "steer")
    taken.update!(durable_id: @conversation.durable_id, receipt: { id: 61 }, accepted_at: Time.current)
    old = Conversation::Submission.prepare(@conversation, "Old", request_id: "taken-old", when_busy: "steer")
    old.update!(durable_id: @conversation.durable_id, receipt: { id: 60 }, accepted_at: Conversation::Submission::RESEND_FOR.ago)

    ConversationRecoveryJob.perform_now
    assert_nil taken.reload.acknowledged_at, "one taken this minute is its sender's to acknowledge"

    travel Conversation::Submission::ON_ITS_WAY + 1.second do
      ConversationRecoveryJob.perform_now
      assert taken.reload.acknowledged_at
      assert_nil old.reload.acknowledged_at
      assert_equal "idle", @conversation.reload.execution_status, "a late acknowledgment does not revive a run"
    end
    assert_not_requested sent
  end

  private
    def capture_log
      io, was = StringIO.new, Rails.logger
      Rails.logger = ActiveSupport::Logger.new(io)
      yield
      io.string
    ensure
      Rails.logger = was
    end

    def sweep = perform_enqueued_jobs(only: AnswerBackJob) { ConversationRecoveryJob.perform_now }

    # Its owner texted the agent, whose run is still going; the stub of voip.ms the line would go through.
    def texted_in
      install_voipms_settings
      texts = stub_voipms
      agent = @conversation.agent
      agent.update_columns(phone_number: "6475550123")
      submission = @conversation.submissions.create!(request_id: "text:#{agent.id}:1", input_digest: "d",
        payload_digest: "d", definition_digest: "d", answer_back: { "via" => "Text", "to" => "6045550199" }, accepted_at: Time.current)
      @conversation.messages.create!(role: "user", content: "Can we meet?", entry_id: 1, entry_key: "1", request_id: submission.request_id)
      texts
    end
end

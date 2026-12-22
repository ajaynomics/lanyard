require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/push_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# A send the sidecar queued leaves its queue one of three ways: taken in (its
# words come back as an entry), taken back by the person, or withdrawn with a
# run, never read. Only the last is lost, and it is said, never dropped quietly.
class Conversation::QueuedMailTest < ActiveSupport::TestCase
  include AgentTestHelper, PushTestHelper, VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_push_settings
    @conversation = create_conversation(create_user.agents.sole)
    subscribe(@conversation.agent.user)
    @queued = [ { id: "31", mode: "followUp", text: "Rome, not Paris", pictures: 0 } ]
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return { { body: { status: "running", queued: @queued }.to_json } }
    @entries, @pulls = [], 0
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return do
      @pulls += 1
      { body: { entries: @entries, cursor: @entries.size.nonzero?, more: false }.to_json }
    end
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 31, status: "queued" }.to_json)
    @conversation.submit("Rome, not Paris", request_id: "rome")
    @submission = @conversation.submissions.sole
    assert_nil @submission.compacted_at, "a queued send keeps its body while it waits"
    @taken_in = { id: "u1", entryId: 1, role: "user", content: "Rome, not Paris", requestId: "rome" }
  end
  teardown do
    remove_voipms_settings
    remove_push_settings
    remove_sidecar_settings
  end

  test "one withdrawn with its run, never read, is marked failed and said once" do
    @queued = []

    assert_difference -> { @pulls }, 1 do
      @conversation.reload.refresh_status!
    end
    @conversation.reload.refresh_status!

    assert @submission.reload.failed_at
    assert_equal [ @conversation.unsent_words ], notices
    assert_nil @submission.answered_back_at, "words typed in the app have no one to answer"
  end

  test "one taken in, its words already here, is let go without a pull and nobody is told" do
    @entries = [ @taken_in ]
    @conversation.sync!
    @queued = []

    assert_no_difference -> { @pulls } do
      @conversation.reload.refresh_status!
    end

    assert @submission.reload.compacted_at
    assert_nil @submission.failed_at
    assert_empty notices
  end

  test "taken in between the snapshot and the judgment: the one pull finds its words, it is let go, nobody told" do
    @queued = []
    @entries = [ @taken_in ]

    assert_difference -> { @pulls }, 1 do
      @conversation.reload.refresh_status!
    end

    assert @submission.reload.compacted_at
    assert_nil @submission.failed_at
    assert_empty notices
  end

  test "a pull that fails marks nothing" do
    @queued = []
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(status: 503)

    assert_raises(DurableAssistants::PiDurable::Client::Error) { @conversation.reload.refresh_status! }

    assert_nil @submission.reload.failed_at
    assert_nil @submission.compacted_at
    assert_empty notices
  end

  test "a loss that can't be recorded is never said" do
    @queued = []
    Conversation::Submission.define_method(:update!) { |*| raise ActiveRecord::RecordNotSaved }

    assert_raises(ActiveRecord::RecordNotSaved) { @conversation.reload.refresh_status! }
    Conversation::Submission.remove_method(:update!)

    assert_nil @submission.reload.failed_at
    assert_nil @submission.answered_back_at
    assert_empty notices
  ensure
    Conversation::Submission.remove_method(:update!) if Conversation::Submission.instance_methods(false).include?(:update!)
  end

  test "the person's own send taken back is let go, never said as lost" do
    stub_request(:delete, "#{SIDECAR}/v1/conversations/12/queued/31").with(query: hash_including({}))
      .to_return(body: { withdrawn: true }.to_json)

    assert @conversation.withdraw_queued("31")
    assert @submission.reload.compacted_at
    @queued = []
    @conversation.reload.refresh_status!

    assert_nil @submission.reload.failed_at
    assert_empty notices
  end

  test "one still in the queue is left alone, with no pull" do
    assert_no_difference -> { @pulls } do
      @conversation.reload.refresh_status!
    end

    assert_nil @submission.reload.compacted_at
    assert_nil @submission.failed_at
    assert_empty notices
  end

  # A pause may yet hold it again (Holding#hold_queued): it is judged once the agent holds no more.
  test "nothing is judged while the agent holds" do
    @queued = []
    @conversation.agent.update_columns(paused_at: Time.current)

    @conversation.reload.refresh_status!

    assert_nil @submission.reload.compacted_at
    assert_nil @submission.failed_at
    assert_empty notices
  end

  test "two gone at once, one already here and one taken in meanwhile: one pull, both let go" do
    paris = queued_send("paris", 32)
    @entries = [ @taken_in ]
    @conversation.sync!
    @entries << { id: "u2", entryId: 2, role: "user", content: "Paris", requestId: "paris" }
    @queued = []

    assert_difference -> { @pulls }, 1 do
      @conversation.reload.refresh_status!
    end

    assert [ @submission, paris ].all? { it.reload.compacted_at }
    assert [ @submission, paris ].none?(&:failed_at)
    assert_empty notices
  end

  # A held copy goes under its own id (Submission#held_copy); its words and its
  # original's are one message (Submission.first_sent), as Conversation#went counts them.
  test "a send whose words came back under its held copy's id, or a copy under its original's, is let go" do
    copy = queued_send("paris:held", 32)
    @entries = [ @taken_in.merge(requestId: "rome:held"), { id: "u2", entryId: 2, role: "user", content: "Paris", requestId: "paris" } ]
    @queued = []

    @conversation.reload.refresh_status!

    assert [ @submission, copy ].all? { it.reload.compacted_at }
    assert [ @submission, copy ].none?(&:failed_at)
    assert_empty notices
  end

  test "a lost text is answered with the plain line, once" do
    install_voipms_settings
    texts = stub_voipms
    @conversation.agent.update_columns(phone_number: "6475550123")
    text = queued_send("text:#{@conversation.agent.id}:1", 32, answer_back: { "via" => "Text", "to" => "6045550199" })

    perform_enqueued_jobs(only: AnswerBackJob) do
      @conversation.reload.refresh_status!
      @conversation.reload.refresh_status!
    end

    assert text.reload.failed_at
    assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_in(texts)
  end

  private
    # A send the sidecar queued and Rails acknowledged, as Submission#deliver leaves it.
    def queued_send(request_id, receipt_id, answer_back: nil)
      @conversation.submissions.create!(request_id: request_id, input_digest: "d", payload_digest: "d", definition_digest: "d",
        payload: "{}", answer_back: answer_back, receipt: { "id" => receipt_id, "status" => "queued" },
        accepted_at: Time.current, acknowledged_at: Time.current)
    end

    def notices
      enqueued_jobs.filter_map do |job|
        payload = job["arguments"].last
        payload["body"] if job["job_class"] == "Push::DeliveryJob" && payload["kind"] == "error"
      end
    end
end

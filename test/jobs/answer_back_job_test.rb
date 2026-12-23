require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Her answer back to a text (AnswerBackJob). When all her run did was get her
# screen link, her owner's phone gets the approved line and the bare link, two
# texts, not her words around it: on a live install, 7 Dec 2026, a 316-character
# answer to "show me your screen" went as seven.
class AnswerBackJobTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  LINK = "x.test/s/c-abc-#{"x" * 43}"
  WORDS = "Here is my screen, live for the next ten minutes. Open it signed in, and you can watch me fill in the form " \
    "and type the code the site sends you. If the link has gone stale by the time you see this, just ask again."

  setup do
    install_voipms_settings
    @agent = create_user(name: "Ines").agents.sole
    @agent.update!(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    @texts = stub_voipms
    @submission = @conversation.submissions.create!(request_id: "text:#{@agent.id}:900", input_digest: "d", payload_digest: "d",
      definition_digest: "d", answer_back: { "via" => "Text", "to" => CELL })
  end

  teardown { remove_voipms_settings }

  test "a run whose only call was screen_link texts the approved line, then the bare link" do
    called "screen_link", { "link" => LINK, "expiresAt" => 10.minutes.from_now.iso8601 }

    with_setting(:oidc, :name, "Acorn") { answer_back }

    assert_equal [ "Here's my screen. Open it within 10 minutes, signed in to Acorn.", LINK ], texts_in(@texts)
    assert texts_in(@texts).all? { it.length <= 70 }
  end

  test "where the install names no provider, the screen link's line says SSO" do
    called "screen_link", { "link" => LINK, "expiresAt" => 10.minutes.from_now.iso8601 }

    answer_back

    assert_equal "Here's my screen. Open it within 10 minutes, signed in to SSO.", texts_in(@texts).first
  end

  test "a run that called anything else besides texts her own words" do
    called "screen_link", { "link" => LINK, "expiresAt" => 10.minutes.from_now.iso8601 }
    called "read_calendar", { "events" => [] }, call_id: "c2"

    answer_back

    assert_equal [ [ "sendMMS", WORDS ] ], @texts.map { it.values_at("method", "message") }
  end

  test "a run with no screen link texts her own words" do
    answer_back

    assert_equal [ [ "sendMMS", WORDS ] ], @texts.map { it.values_at("method", "message") }
  end

  # Live on a live install: a 10-line reply went as ten texts over 95 seconds, one a line, an approval's ask landed among
  # them, and her phone got three of the ten. A reply that fits one SMS is one text, whatever its lines.
  test "a ten-line reply that fits one SMS goes as one text" do
    lines = (1..10).map { "#{it}. ok" }.join("\n")

    answer_back(lines)

    assert_equal 1, texts_in(@texts).size
    assert_equal lines, texts_in(@texts).sole, "its lines and numbers whole"
  end

  test "a long reply goes as one whole MMS with no pause, and screen link sends both items from one job" do
    words = (1..12).map { "Point #{it} is about the quote for Thursday's job." }.join(" ")
    assert_no_enqueued_jobs { AnswerBackJob.perform_now(@submission, Message.new(role: "assistant", content: words)) }

    assert_equal [ [ "sendMMS", words ] ], @texts.map { it.values_at("method", "message") }
    assert_empty @voipms_pauses
  end

  # The parts of a reply go back to back from one job; an approval's ask for the same agent waits for that job.
  test "an approval's ask and her reply wait on one another, for the same agent, and not for another's" do
    reply = Message.new(role: "assistant", content: "Done.")
    ask = ApprovalTextJob.new(Struct.new(:agent).new(@agent), "ask")
    assert_equal AnswerBackJob.new(@submission, reply).concurrency_key, ask.concurrency_key
    assert ask.concurrency_key.present?
    other = Struct.new(:agent).new(create_user(name: "Robin").agents.sole)
    assert_not_equal ask.concurrency_key, ApprovalTextJob.new(other, "ask").concurrency_key
  end

  # A text that can't go is hers to know of, as a send_text refused is: she can send it by email, or say so.
  test "an answer back past one SMS with a long link goes whole as one MMS; one expanding past TEXT_LIMIT tells her thread once" do
    link_reply = "Here's your link: https://example.com/#{"a" * 200}"
    answer_back link_reply
    assert_equal [ [ "sendMMS", link_reply ] ], @texts.map { it.values_at("method", "message") }
    assert_empty reports

    @texts.clear
    answer_back("…" * 700)

    assert_empty texts_in(@texts)
    told = reports
    assert_equal 1, told.size
    assert_match "was not sent", told.sole
    assert_match "too long for a text", told.sole
  end

  # Telnyx takes fewer characters a text than voip.ms (Telnyx::TEXT_LIMIT):
  # a long answer from a Telnyx number is cut to that, and goes.
  test "a long answer back from a Telnyx number is cut to Telnyx's 1,600 characters and goes" do
    TelnyxNumber.create!(number: @agent.phone_number, messaging_profile_id: "profile-#{@agent.phone_number}", registered_at: Time.current)
    previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ @agent.phone_number ])
    telnyx = []
    stub_request(:post, "https://api.telnyx.com/v2/messages").to_return do |request|
      telnyx << JSON.parse(request.body)["text"]
      { status: 200, body: { data: { id: "out-#{telnyx.size}" } }.to_json }
    end

    answer_back "x" * 1700

    assert_equal [ "#{"x" * 1597}..." ], telnyx
    assert_equal 1600, telnyx.sole.length
    assert_empty reports
    assert_empty texts_in(@texts)
  ensure
    Rails.application.config.x.telnyx.replace(previous) if previous
  end

  test "an answer back voip.ms refuses every time tells her thread once that it didn't go, after its tries" do
    @texts = stub_voipms(status: "sms_failed")

    answer_back "Tuesday works."

    assert_equal [ "Tuesday works." ] * Conversation::AnswerBack::TRIES, texts_in(@texts)
    assert_match "was not sent", reports.sole
  end

  test "an answer back whose later item was refused tells her thread once that part 1 went and the rest was refused" do
    called "screen_link", { "link" => LINK, "expiresAt" => 10.minutes.from_now.iso8601 }
    sent = 0
    @texts = stub_voipms { (sent += 1) == 1 ? { status: "success", sms: 1 } : { status: "sms_failed" } }

    report = assert_error_reported(DurableAssistants::Voipms::Error) { answer_back }

    assert report.handled
    assert_not report.error.exhausted?
    assert_equal 1, report.error.sent_parts
    assert_equal 1 + Conversation::AnswerBack::TRIES, texts_in(@texts).size, "the first item once; the refused second, up to its tries"
    assert_match(/1 of the parts of your answer texted back to #{CELL} went, and the rest was refused: .*sms_failed/, reports.sole)
  end

  test "limit_reached on part 2 of an answer back reports a refused Error and notes the refusal to the agent without retrying" do
    called "screen_link", { "link" => LINK, "expiresAt" => 10.minutes.from_now.iso8601 }

    with_local_voipms({ status: "success", sms: 1 }, { status: "limit_reached" }, { status: "limit_reached" }, { status: "limit_reached" }) do |requests|
      report = assert_error_reported(DurableAssistants::Voipms::Error) { answer_back }

      assert report.handled
      assert report.error.exhausted?
      assert report.error.partial?
      assert_equal 1, report.error.sent_parts
      assert_equal [ :refused, "limit_reached" ], [ report.error.reason, report.error.status ]
      assert_equal 2, requests.size, "part 1 once, part 2 once; no retries after limit_reached"
      assert_equal 1, reports.size
      assert_match(/1 of the parts of your answer texted back to #{CELL} went, and the rest was refused: .*limit_reached/, reports.sole)
      assert_includes reports.sole, "texts can't go until tomorrow"
      assert_no_match(/may or may not have gone/, reports.sole)
    end
  end

  private
    # What her thread is told of answers back that didn't go (AnswerBackReportJob), in order.
    def reports = enqueued_jobs.select { it["job_class"] == "AnswerBackReportJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]).last }

    def called(tool, result, call_id: "c1")
      payload = invocation_payload(@conversation, tool: tool, arguments: {}, call_id: call_id)
      @conversation.invocations.create!(task_id: payload[:taskId], call_id:, tool_name: tool, arguments: {},
        digest: payload[:digest], state: "succeeded", result:)
    end

    def answer_back(words = WORDS)
      reply = Message.new(role: "assistant", content: words)
      AnswerBackJob.perform_now(@submission, reply)
    end
end

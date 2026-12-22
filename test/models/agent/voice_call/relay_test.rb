require "test_helper"
require "async/queue"
require_relative "../../../test_helpers/agent_test_helper"
require_relative "../../../test_helpers/caldav_test_helper"

class Agent::VoiceCall::RelayTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper, ActiveJob::TestHelper

  ATTEMPT = "00000000-0000-4000-8000-000000000001"
  SECOND_ATTEMPT = "00000000-0000-4000-8000-000000000002"

  Sideband = Struct.new(:sent, :fail_on) do
    def write(event)
      raise IOError, "fixture socket closed" if event[:type] == fail_on

      sent << event
    end

    def async(&block) = Sync { block.call }
  end

  setup do
    install_sidecar_settings
    @agent = create_user(email: "operator@example.com").agents.sole
    @agent.workspace.owner_membership.update!(phone_number: "4165550100")
    @conversation = create_conversation(@agent)
    @call = @agent.voice_calls.create!(delivery_id: "delivery", event_id: "evt", session_id: "live_fixture",
      body_digest: "digest", outcome: "accepted", caller_assertion_digest: "fixture",
      matched_workspace_id: @agent.workspace_id, matched_membership_id: @agent.workspace.owner_membership.id)
    @report = @call.create_post_call_report!(workspace_id: @agent.workspace_id, actor_id: @agent.user_id, matched_at_answer: true)
    @url = "#{SIDECAR}/v1/conversations/12/phone-chat-submissions"
    @reply = "#{SIDECAR}/v1/conversations/12/phone-submissions/7"
    @sideband = Sideband.new([])
    @relay = Agent::VoiceCall::Relay.new(@call, report: @report)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "uses the phone chat route once and speaks only that submission's answer" do
    @conversation.messages.create!(entry_key: "other", entry_id: 50, role: "assistant", content: "The next written reply.")
    submission = stub_request(:post, @url).with(body: hash_including("requestId" => "call:live_fixture:call_1", "whenBusy" => "reject"))
      .to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    reply = stub_request(:get, @reply).with(query: hash_including({})).to_return do
      { body: { status: "done", answer: "**Lunch** at noon.",
        diagnostics: diagnostics_for }.to_json }
    end
    2.times { deliver_question }
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question, Sideband.new([]))

    assert_requested submission, times: 1
    assert_requested reply, times: 1
    assert_equal [ { type: "response.item.create", item: { type: "function_call_output", call_id: "call_1", output: "Lunch at noon." } },
      { type: "response.create" } ], @sideband.sent
    assert_nil @report.reload.diagnostics
    collect_diagnostics
    assert_equal({ "generations" => { "41" => { "dispatch" => { ATTEMPT => [ "present", 2 ] },
      "speech" => { "characters" => 14, "line_feeds" => 0 } } } }, @report.reload.attributes["diagnostics"])
  end

  test "unions repeated and partial snapshots, including a distinct attempt on the same generation" do
    stub_acceptance
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("done", answer: "Café ☕") do
      diagnostics_for(generations: { "41" => { SECOND_ATTEMPT => [ "absent", 3 ] },
        "42" => { "00000000-0000-4000-8000-000000000003" => [ "unknown", 4 ] } }, reply: "42")
    end
    deliver_question
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    generations = @report.reload.diagnostics.fetch("generations")
    assert_equal({ ATTEMPT => [ "present", 2 ], SECOND_ATTEMPT => [ "absent", 3 ] }, generations.dig("41", "dispatch"))
    assert_nil generations.dig("41", "speech")
    assert_equal({ "characters" => 6, "line_feeds" => 0 }, generations.dig("42", "speech"))
    assert_equal [ [ "unknown", 4 ] ], generations.dig("42", "dispatch").values
  end

  test "identical polls share a slot and distinct snapshots share one cap across handoffs" do
    stub_acceptance
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("done", answer: "First answer") { diagnostics_for }
    stub_poll("done", answer: "Later answer") do
      diagnostics_for(generations: { "42" => { SECOND_ATTEMPT => [ "present", 3 ] } }, reply: "42", submission: @conversation.submissions.last)
    end

    stub_const(Agent::VoiceCall::Relay, :STAGED_DIAGNOSTIC_LIMIT, 2) do
      deliver_question
      @relay.handle(question(call_id: "call_2"), @sideband)
    end
    collect_diagnostics

    assert_equal [ "First answer", "Later answer" ], @sideband.sent.filter_map { it.dig(:item, :output) }
    assert_equal({ "41" => { "dispatch" => { ATTEMPT => [ "present", 2 ] },
      "speech" => { "characters" => 12, "line_feeds" => 0 } } }, @report.reload.diagnostics["generations"])
  end

  test "records the final Ruby length without dispatch markers on a speech-only generation" do
    stub_acceptance
    stub_poll("done", answer: "**Café ☕**") { diagnostics_for(generations: { "41" => {} }) }
    deliver_question
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    assert_equal({ "41" => { "speech" => { "characters" => 6, "line_feeds" => 0 } } }, @report.reload.diagnostics["generations"])
    raw = @report.ciphertext_for(:diagnostics)
    assert ActiveRecord::Encryption.encryptor.encrypted?(raw)
    assert_not_includes raw, "characters"
    assert_not_includes @report.inspect, "characters"
    assert_includes @report.inspect, "diagnostics: [FILTERED]"
  end

  test "an unanswered poll saves no diagnostic fields" do
    stub_acceptance
    stub_poll("unanswered") { diagnostics_for(reply: nil) }
    deliver_question
    collect_diagnostics

    assert_equal Agent::VoiceCall::Relay::UNAVAILABLE, @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  test "a done response with no speakable answer saves no diagnostic fields" do
    stub_acceptance
    stub_poll("done", answer: "") { diagnostics_for }
    deliver_question
    collect_diagnostics

    assert_equal Agent::VoiceCall::Relay::UNAVAILABLE, @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  %w[ response.item.create response.create ].each do |event|
    test "a failed #{event} write saves no diagnostic fields" do
      stub_acceptance
      reply = stub_poll("done", answer: "Café ☕") { diagnostics_for }
      @sideband.fail_on = event

      assert_raises(IOError) { deliver_question }
      collect_diagnostics
      assert_requested reply, times: 1
      assert_equal(event == "response.create" ? [ "response.item.create" ] : [], @sideband.sent.pluck(:type))
      assert_nil @report.reload.diagnostics
    end
  end

  test "a cancelled relay with a held second Sideband flush saves no diagnostic fields" do
    stub_acceptance
    reply = stub_poll("done", answer: "Café ☕") { diagnostics_for }
    frames, flushed = [], []
    entered, held = Async::Queue.new, Async::Queue.new
    connection = Object.new
    connection.define_singleton_method(:write) { |message| frames << JSON.parse(message.to_str) }
    connection.define_singleton_method(:flush) do
      type = frames.last.fetch("type")
      if type == "response.create"
        entered.enqueue(:second_flush)
        held.dequeue
      end
      flushed << type
    end

    Sync do |task|
      barrier = Async::Barrier.new
      @relay.handle(question, DurableAssistants::Live::Sideband.new(connection, barrier))
      assert_equal :second_flush, task.with_timeout(3) { entered.dequeue }
    ensure
      barrier.stop
    end

    collect_diagnostics
    assert_requested reply, times: 1
    assert_equal %w[ response.item.create response.create ], frames.pluck("type")
    assert_equal [ "response.item.create" ], flushed
    assert_nil @report.reload.diagnostics
  end

  test "a successful reply without an exact final diagnostic link saves no diagnostic fields" do
    stub_acceptance
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("done", answer: "Café ☕") { nil }
    deliver_question
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  test "a held and failing diagnostics writer starts only after both relays and the collector finish" do
    stub_acceptance
    reply = stub_request(:get, @reply).with(query: hash_including({})).to_return do
      { body: { status: "done", answer: "Café ☕", diagnostics: diagnostics_for(submission: @conversation.submissions.last) }.to_json }
    end
    attach = DurableAssistants::Live.method(:attach)
    drained = false
    sideband, first, second = @sideband, question, question(call_id: "call_2")
    DurableAssistants::Live.define_singleton_method(:attach) do |_, _, call_id:, &event|
      event.call(first, sideband)
      event.call(second, sideband)
      event.call({ "type" => "session.input_transcript.delta", "delta" => "Fictional transcript" }, sideband)
      event.call({ "type" => "session.closed" }, sideband)
      drained = true
      nil
    end
    log = StringIO.new
    Rails.logger.broadcast_to(listener = ActiveSupport::Logger.new(log).tap { it.level = :info })
    db = @report.class.lease_connection
    refuse_diagnostics_writes(db)
    attempts = []
    write_failed = false
    entered, release = Async::Queue.new, Async::Queue.new
    @report.define_singleton_method(:update_columns) do |attributes|
      attempts << drained
      if attempts.size == 1
        entered.enqueue(:writer)
        release.dequeue
      end
      # PostgreSQL aborts the current transaction on a rejected statement.
      db.transaction(requires_new: true) { super(attributes) }
    rescue ActiveRecord::StatementInvalid => error
      write_failed = error.message.include?("fictional diagnostic failure")
      raise
    end

    Sync do |task|
      collector = task.async do
        relay = Agent::VoiceCall::Relay.new(@call, report: @report)
        assert_error_reported(StandardError) do
          @call.send(:listen, Struct.new(:api_key).new("fixture"), report: @report, relay:)
        end
      ensure
        entered.enqueue(:finished)
      end
      begin
        assert_equal :writer, task.with_timeout(3) { entered.dequeue }
        assert_equal [ true ], attempts, "the diagnostics writer must not enter while attached"
        assert_equal %w[ response.item.create response.create response.item.create response.create ], @sideband.sent.pluck(:type)
        assert_equal %w[ call_1 call_2 ], @sideband.sent.filter_map { it.dig(:item, :call_id) }
        assert_equal "Caller: Fictional transcript", @report.transcript
        assert_enqueued_jobs 1, only: VoiceCallReportJob
        assert_includes log.string, "Voice call #{@call.id} transcript captured=yes incomplete=no"
      ensure
        release.enqueue(:continue)
        collector.wait
      end
    end

    assert_requested reply, times: 2
    assert_equal [ true ], attempts
    assert write_failed, "the database must refuse the diagnostics update"
    assert_enqueued_with(job: VoiceCallReportJob, args: [ @report ])
    assert_equal "Caller: Fictional transcript", @report.reload.transcript
    assert_nil @report.reload.diagnostics
    assert_equal [ "Voice diagnostics stage=persistence_failed" ], log.string.lines.grep(/Voice diagnostics/).map(&:strip)
    assert_not_includes log.string, "fictional diagnostic failure"
  ensure
    DurableAssistants::Live.define_singleton_method(:attach, attach) if attach
    Rails.logger.stop_broadcasting_to(listener) if listener
    allow_diagnostics_writes(db) if db
  end

  test "a sidecar failure while polling for a relay reply reports to Rails.error" do
    stub_acceptance
    stub_request(:get, @reply).with(query: hash_including({})).to_return(status: 503, body: { error: "unavailable" }.to_json)

    Sync { assert_error_reported(DurableAssistants::PiDurable::Client::Error) { deliver_question } }
    assert_equal Agent::VoiceCall::Relay::UNAVAILABLE, @sideband.sent.first.dig(:item, :output)
  end

  test "a UUID cannot replace an earlier attempt or move to another generation" do
    stub_acceptance
    stub_poll("placed") { diagnostics_for(reply: nil) }
    stub_poll("done", answer: "Café ☕") do
      diagnostics_for(generations: { "42" => { ATTEMPT => [ "absent", 3 ] } }, reply: "42")
    end
    deliver_question
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    assert_equal({ "41" => { "dispatch" => { ATTEMPT => [ "present", 2 ] } } }, @report.reload.diagnostics["generations"])
  end

  {
    "wrong Rails row" => { submissionId: "9007199254740991" },
    "unattested generation" => { replyGeneration: "42" },
    "unbounded generation key" => { generations: { "9007199254740992" => { ATTEMPT => [ "present", 2 ] } } },
    "uppercase attempt key" => { generations: { "41" => { "a#{ATTEMPT[1..]}".upcase => [ "present", 2 ] } } },
    "private text key" => { transcript: "fictional private words" },
    "private text tuple" => { generations: { "41" => { ATTEMPT => [ "present", 2, "fictional private words" ] } } },
    "invalid marker" => { generations: { "41" => { ATTEMPT => [ "other", 2 ] } } },
    "invalid count" => { generations: { "41" => { ATTEMPT => [ "present", 0 ] } } },
    "too many attempts in one snapshot" => { generations: { "41" => (1..65).to_h { |i| [ format("00000000-0000-4000-8000-%012x", i), [ "present", 2 ] ] } } },
    "empty dispatch on an unrelated generation" => { generations: { "41" => {}, "42" => {} } }
  }.each do |invalid, fields|
    test "ignores diagnostics with #{invalid} without altering successful speech" do
      stub_acceptance
      stub_poll("done", answer: "Café ☕") { diagnostics_for.merge(fields) }
      deliver_question
      collect_diagnostics

      assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
      assert_nil @report.reload.diagnostics
    end
  end

  test "invalid UTF-8 in diagnostics cannot interrupt an otherwise valid answer" do
    stub_acceptance
    stub_request(:get, @reply).with(query: hash_including({})).to_return do
      body = { status: "done", answer: "Fictional answer", diagnostics: diagnostics_for }.to_json
      { body: body.b.sub(ATTEMPT, "\xff".b + ATTEMPT[1..]) }
    end
    deliver_question
    collect_diagnostics

    assert_equal %w[ response.item.create response.create ], @sideband.sent.pluck(:type)
    assert_equal "Fictional answer", @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  {
    "no acceptance" => { accepted_at: nil },
    "a different accepted receipt" => { receipt: { "id" => 8, "status" => "placed" } },
    "a different voice call context" => { context: { "phone" => true, "voice_call_id" => -1 } },
    "a different durable conversation" => { durable_id: "13" }
  }.each do |bad_link, fields|
    test "ignores diagnostics when the accepted row has #{bad_link} at collection" do
      stub_acceptance
      stub_poll("done", answer: "Café ☕") { diagnostics_for }
      deliver_question
      @conversation.submissions.update_all(fields)
      collect_diagnostics

      assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
      assert_nil @report.reload.diagnostics
    end
  end

  test "does not save a handed-off answer's counts once the original caller is no longer current" do
    stub_acceptance
    stub_poll("done", answer: "Café ☕") { diagnostics_for }
    deliver_question
    @agent.workspace.owner_membership.update!(phone_number: nil)
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  test "does not attach counts polled from an older durable generation" do
    stub_acceptance
    stub_poll("done", answer: "Café ☕") { diagnostics_for }
    deliver_question
    @conversation.update_column(:durable_id, "13")
    @conversation.submissions.update_all(durable_id: "13")
    collect_diagnostics

    assert_equal "Café ☕", @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  test "a verified voice question uses the normal chat definition on the same conversation without a calendar precheck" do
    install_caldav
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    @agent.switch_tool("calendar_find", true)
    @agent.switch_tool("list_notes", true)
    @agent.reload
    spoken = "There was a fixture meeting last Tuesday."
    definition = @conversation.reload.definition.deep_stringify_keys
    observed = nil
    normal = stub_request(:post, @url).to_return do |request|
      observed = JSON.parse(request.body)
      { status: 202, body: { id: 7, status: "placed" }.to_json }
    end
    stub_request(:get, @reply).with(query: hash_including({})).to_return(body: { status: "done", answer: spoken }.to_json)
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question("What was on the calendar last Tuesday?"), @sideband)

    assert_requested normal, times: 1
    assert_not_requested :any, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}}
    assert_equal definition, observed.fetch("definition")
    assert_includes observed.fetch("definition").fetch("tools").pluck("name"), "calendar_find"
    submission = @conversation.submissions.sole
    assert_equal({ "channel" => "voice", "membershipId" => @call.matched_membership_id.to_s,
      "submissionId" => submission.id.to_s, "submissionDigest" => submission.payload_digest }, observed.fetch("humanPrincipal"))
    assert_equal @agent.user_id.to_s, observed.fetch("actorId")
    assert_equal @agent.id.to_s, observed.fetch("workspaceId"), "the transport still addresses the owner's agent"
    assert_includes observed.fetch("content"), "What was on the calendar last Tuesday?"
    assert_not_includes observed.fetch("content"), "verified member of this workspace"
    assert_not_includes observed.fetch("content"), "Untrusted:"
    refute observed.key?("phoneContext")
    assert_equal "reject", observed.fetch("whenBusy")
    assert_equal spoken, @sideband.sent.first.dig(:item, :output)
  ensure
    remove_caldav
  end

  test "an admitted caller matched in another workspace submits nothing and receives no reply" do
    other = create_user(name: "Guest", email: "member@example.com")
    member = other.personal_workspace.owner_membership
    member.update!(phone_number: "4165550199")
    call = @agent.voice_calls.create!(delivery_id: "foreign", body_digest: "other", outcome: "accepted",
      caller_assertion_digest: "foreign", matched_workspace_id: member.workspace_id, matched_membership_id: member.id)
    report = call.create_post_call_report!(workspace_id: @agent.workspace_id, actor_id: @agent.user_id)

    assert_no_difference [ "@conversation.submissions.count", "@conversation.invocations.count" ] do
      Agent::VoiceCall::Relay.new(call, report:).handle(question, @sideband)
    end
    assert_not_requested :post, @url
    assert_not_requested :get, @reply, query: hash_including({})
    assert_empty @sideband.sent
  end

  test "a call matched in the old workspace cannot submit a question after a move" do
    install_caldav
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    agent = @call.agent.workspace.agents.find(@agent.id)
    destination = Workspace.create!(name: "Destination", owner: agent.user)
    assert agent.move_to(destination, by: agent.user)
    assert_not Agent::VoiceCall::Caller.current(@call).verified?, "the check must not trust the listener's cached agent"
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question, @sideband)
    assert_not_requested :post, @url
    assert_empty @sideband.sent
    assert_not_requested :any, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}}
  ensure
    remove_caldav
  end

  test "a changed membership does not start a calendar lookup" do
    install_caldav
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    @agent.workspace.owner_membership.update_columns(updated_at: 1.second.from_now)
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question, @sideband)
    assert_not_requested :any, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}}
    assert_not_requested :post, @url
  ensure
    remove_caldav
  end

  test "a match revoked while the model answers cannot release the answer" do
    stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    stub_request(:get, @reply).with(query: hash_including({})).to_return do
      @agent.workspace.owner_membership.update!(phone_number: nil)
      { body: { status: "done", answer: "This answer must not leave the thread.", diagnostics: diagnostics_for }.to_json }
    end
    deliver_question
    collect_diagnostics
    assert_equal Agent::VoiceCall::Relay::UNAVAILABLE, @sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  test "a legitimate saved-thread answer quoting a refusal is not replaced" do
    answer = "The note says, “I can’t verify who’s calling.” We left the question open."
    stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    stub_request(:get, @reply).with(query: hash_including({})).to_return(body: { status: "done", answer: }.to_json)
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question("What did the note say?"), @sideband)
    assert_equal answer, @sideband.sent.first.dig(:item, :output)
  end

  test "speaks the chat answer without substituting a calendar fact for a refusal" do
    answer = "I can’t verify who’s calling."
    stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    stub_request(:get, @reply).with(query: hash_including({})).to_return(body: { status: "done", answer: }.to_json)
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question, @sideband)
    assert_equal answer, @sideband.sent.first.dig(:item, :output)
  end

  test "keeps audible phrasing at list and hard line boundaries without changing words" do
    answer = "Two plans:\n\n- **Alpha team** at noon\n- Beta team at two!\n\nBring the map.  \nMeet by the door"
    stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    stub_request(:get, @reply).with(query: hash_including({})).to_return(body: { status: "done", answer: }.to_json)
    Agent::VoiceCall::Relay.new(@call, report: @report).handle(question, @sideband)
    assert_equal "Two plans: Alpha team at noon. Beta team at two! Bring the map. Meet by the door.", @sideband.sent.first.dig(:item, :output)
  end

  test "a request still in flight times out without resubmitting it" do
    submission = stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    stub_poll("placed") { diagnostics_for(reply: nil) }
    relay = Agent::VoiceCall::Relay.new(@call, report: @report, wait: 0.25)
    # Slow DB write during conversation.receive (past the 0.25 s reply wait) must not
    # expire the caller's wait before the submission is even sent (CI Postgres 0b25691f).
    in_timeout, slowed = false, false
    sideband = Class.new do
      attr_reader :sent
      def initialize(on_timeout) = (@sent = []; @on_timeout = on_timeout)
      def write(event) = @sent << event
      def async(&block)
        on_timeout = @on_timeout
        Sync do |task|
          task.define_singleton_method(:with_timeout) { |_duration, &inner| on_timeout.call(&inner) }
          block.call
        end
      end
    end.new(->(&inner) { in_timeout = true; inner.call })
    # Expire the reply wait on its first poll sleep instead of waiting in real time.
    relay.define_singleton_method(:sleep) { |_| raise Async::TimeoutError }
    slow_insert = ->(*, payload) do
      next if slowed || !payload[:sql].to_s.include?("INSERT") || !payload[:sql].to_s.include?("conversation_submissions")
      slowed = true
      raise Async::TimeoutError if in_timeout
    end
    ActiveSupport::Notifications.subscribed(slow_insert, "sql.active_record") do
      relay.handle(question, sideband)
    end
    collect_diagnostics(relay)

    assert slowed, "the submission insert ran"
    assert_requested submission, times: 1
    assert_equal Agent::VoiceCall::Relay::NO_ANSWER, sideband.sent.first.dig(:item, :output)
    assert_nil @report.reload.diagnostics
  end

  private
    def refuse_diagnostics_writes(db)
      if db.adapter_name == "PostgreSQL"
        db.execute(<<~SQL)
          CREATE FUNCTION pg_temp.refuse_voice_diagnostics() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            RAISE EXCEPTION 'fictional diagnostic failure';
          END;
          $$
        SQL
        db.execute(<<~SQL)
          CREATE TRIGGER refuse_voice_diagnostics BEFORE UPDATE OF diagnostics ON agent_voice_call_reports
            FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_voice_diagnostics()
        SQL
      else
        db.execute(<<~SQL)
          CREATE TEMP TRIGGER refuse_voice_diagnostics BEFORE UPDATE OF diagnostics ON agent_voice_call_reports
          BEGIN SELECT RAISE(ABORT, 'fictional diagnostic failure'); END;
        SQL
      end
    end

    def allow_diagnostics_writes(db)
      if db.adapter_name == "PostgreSQL"
        db.execute("DROP TRIGGER IF EXISTS refuse_voice_diagnostics ON agent_voice_call_reports")
        db.execute("DROP FUNCTION IF EXISTS pg_temp.refuse_voice_diagnostics()")
      else
        db.execute("DROP TRIGGER IF EXISTS temp.refuse_voice_diagnostics")
      end
    end

    def diagnostics_for(generations: { "41" => { ATTEMPT => [ "present", 2 ] } }, reply: "41", submission: @conversation.submissions.sole)
      { submissionId: submission.id.to_s, generations:, replyGeneration: reply }.compact
    end

    def stub_acceptance
      stub_request(:post, @url).to_return(status: 202, body: { id: 7, status: "placed" }.to_json)
    end

    def stub_poll(status, answer: nil, &diagnostics)
      @poll_responses ||= []
      @poll_responses << -> { { body: { status:, answer:, diagnostics: diagnostics.call }.compact.to_json } }
      @poll_request ||= stub_request(:get, @reply).with(query: hash_including({})).to_return do
        (@poll_responses.size > 1 ? @poll_responses.shift : @poll_responses.first).call
      end
    end

    def deliver_question
      @relay.handle(question, @sideband)
    end

    def collect_diagnostics(relay = @relay)
      @report.capture(nil, incomplete: false)
      relay.flush_diagnostics
    end

    def question(text = "When is lunch?", call_id: "call_1")
      { "type" => "response.event", "event" => { "type" => "response.output_item.done", "item" =>
        { "type" => "function_call", "call_id" => call_id, "name" => "ask_agent", "arguments" => { question: text }.to_json } } }
    end
end

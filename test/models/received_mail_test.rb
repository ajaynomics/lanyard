require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ReceivedMailTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
    @conversation.update!(durable_id: "c-1")
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/c-1/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "deliver_to stays silent on transient persisted Client::Error and the sweep reports once via PollingOutage" do
    sender = "secret-sender@private.example"
    recipient = "secret-desk@agents.example"
    subject_line = "Confidential payroll 555-0199"
    secret_body = "Private SSN 999-00-1111 body content"
    mail = Mail.new(from: sender, to: recipient, subject: subject_line, body: secret_body, message_id: "<transient-1@private.example>")

    stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 502, body: { error: "operation_failed", message: "refused #{sender} #{recipient} #{secret_body}" }.to_json)

    previous_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    freeze_time do
      immediate = capture_errors do
        assert_nothing_raised { ReceivedMail.new(mail, message_id: "transient-1@private.example").deliver_to(@agent) }
      end
      assert_empty immediate, "transient persisted Client::Error must not report immediately, got #{immediate.inspect}"

      submission = @conversation.submissions.find_by!(request_id: "email:#{@agent.id}:transient-1@private.example")
      assert_includes Conversation::Submission.left_behind, submission

      assert_empty capture_errors { ConversationRecoveryJob.perform_now }

      travel PollingOutage::FOR
      reported = capture_errors { ConversationRecoveryJob.perform_now }
      matches = reported.select { it[:error].is_a?(DurableAssistants::PiDurable::Client::Error) }
      assert_equal 1, matches.size, "expected 1 Client::Error report from sweep PollingOutage, got #{reported.inspect}"
      entry = matches.sole
      assert_equal true, entry[:handled]
      assert_equal :error, entry[:severity]
      [ sender, recipient, subject_line, secret_body, "555-0199", "999-00-1111" ].each do |secret|
        assert_not_includes entry[:error].message + "\n" + entry[:context].inspect, secret
      end

      assert_empty capture_errors { ConversationRecoveryJob.perform_now }

      travel Conversation::Submission::RESEND_FOR
      assert_empty capture_errors { ConversationRecoveryJob.perform_now }
      assert submission.reload.given_up_at, "past RESEND_FOR the sweep gives it up"
      assert_nil submission.answered_back_at, "no answer_back, so no one is answered"
    end
  ensure
    Rails.cache = previous_cache if defined?(previous_cache) && previous_cache
  end

  test "deliver_to dedups duplicate non-gmail request_id across differing found_in without re-running answered or reporting" do
    mail = Mail.new(from: "sender@example.net", to: "desk@example.com", subject: "Quote", body: "Hello", message_id: "<dup-1@example.net>")
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 202, body: { id: 1, status: "queued" }.to_json)

    calendar_calls = 0
    original = CalendarReply.method(:in)
    CalendarReply.define_singleton_method(:in) do |m|
      calendar_calls += 1
      original.call(m)
    end

    reported = capture_errors do
      ReceivedMail.new(mail, message_id: "dup-1@example.net").deliver_to(@agent)
      ReceivedMail.new(mail, message_id: "dup-1@example.net", found_in: [ "old@example.com", "INBOX" ]).deliver_to(@agent)
      ReceivedMail.new(mail, message_id: "dup-1@example.net", found_in: [ "old@example.com", "Sent" ]).deliver_to(@agent)
    end

    assert_empty reported
    assert_requested sent, times: 1
    assert_equal 1, calendar_calls, "answered must not run again for duplicate request_id"
    assert_equal 1, @conversation.submissions.where(request_id: "email:#{@agent.id}:dup-1@example.net").count
  ensure
    CalendarReply.define_singleton_method(:in, original) if defined?(original) && original
  end

  test "deliver_to returns on any existing submission regardless of state for both non-gmail and gmail" do
    mail = Mail.new(from: "sender@example.net", to: "desk@example.com", subject: "Hi", body: "Body", message_id: "<unfinished-1@example.net>")
    request_id = "email:#{@agent.id}:unfinished-1@example.net"
    Conversation::Submission.prepare(@conversation, "Earlier", request_id: request_id, when_busy: "followUp")
    stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 503, body: { error: "unavailable" }.to_json)

    calendar_calls = 0
    original = CalendarReply.method(:in)
    CalendarReply.define_singleton_method(:in) do |m|
      calendar_calls += 1
      original.call(m)
    end

    reported = capture_errors do
      assert_nil ReceivedMail.new(mail, message_id: "unfinished-1@example.net").deliver_to(@agent)
      assert_nil ReceivedMail.new(mail, message_id: "unfinished-1@example.net", source: :gmail).deliver_to(@agent)
    end

    assert_empty reported
    assert_equal 0, calendar_calls
    assert_not_requested :post, "#{SIDECAR}/v1/conversations/c-1/submissions"
  ensure
    CalendarReply.define_singleton_method(:in, original) if defined?(original) && original
  end

  test "a crash between accepting mail and acknowledging it is finished by the sweep, never sent twice, for every source" do
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    crash = Class.new(StandardError)
    original = Conversation::Submission.instance_method(:acknowledge!)
    crashes = 0

    [ nil, :gmail ].each_with_index do |source, index|
      message_id = "crash-#{index}@example.net"
      mail = Mail.new(from: "sender@example.net", to: "desk@example.com", subject: "Hi", body: "Body", message_id: "<#{message_id}>")
      crashes = 0
      Conversation::Submission.define_method(:acknowledge!) { (crashes += 1) == 1 ? raise(crash) : original.bind_call(self) }
      assert_raises(crash) { ReceivedMail.new(mail, message_id: message_id, source: source).deliver_to(@agent) }
      Conversation::Submission.define_method(:acknowledge!, original)

      submission = @conversation.submissions.find_by!(request_id: "email:#{@agent.id}:#{message_id}")
      assert submission.accepted_at
      assert_nil submission.acknowledged_at

      assert_empty capture_errors { ReceivedMail.new(mail, message_id: message_id, source: source).deliver_to(@agent) }
      travel 2.minutes do
        ConversationRecoveryJob.perform_now
        assert submission.reload.acknowledged_at, "source #{source.inspect}: an accepted send is acknowledged by the sweep"
      end
      assert_requested sent, times: index + 1
    end
  ensure
    Conversation::Submission.define_method(:acknowledge!, original) if original
  end

  test "deliver_to reports unpersisted Client::Error directly without RuntimeError wrapper or secrets" do
    sender = "secret-sender@private.example"
    secret_body = "Private SSN 999-00-1111"
    oversized_id = "x" * 1_100
    mail = Mail.new(from: sender, to: "desk@agents.example", subject: "Payroll", body: secret_body)

    reported = capture_errors do
      assert_nothing_raised { ReceivedMail.new(mail, message_id: oversized_id).deliver_to(@agent) }
    end

    assert_equal 0, @conversation.submissions.count
    assert_equal 1, reported.size
    entry = reported.sole
    assert_instance_of DurableAssistants::PiDurable::Client::Error, entry[:error]
    assert_equal true, entry[:handled]
    assert_equal :error, entry[:severity]
    assert_equal({ agent_id: @agent.id }, entry[:context].except(:rails))
    [ sender, secret_body, "999-00-1111" ].each do |secret|
      assert_not_includes entry[:error].message + "\n" + entry[:context].inspect, secret
    end
  end

  test "deliver_to reports Mismatch, ImagesRefused, and TooLarge directly without RuntimeError wrapper, and raises Conflict reported unhandled" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 422, body: { error: "images_unsupported" }.to_json)
    mail = Mail.new(from: "a@example.com", to: "b@example.com", subject: "Pic", body: "Look")
    reported = capture_errors do
      assert_nothing_raised { ReceivedMail.new(mail, message_id: "img-1@example.com").deliver_to(@agent) }
    end
    assert_equal [ Conversation::ImagesRefused ], reported.map { it[:error].class }
    assert_equal({ agent_id: @agent.id }, reported.sole[:context].except(:rails))

    stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 409, body: { error: "request_conflict" }.to_json)
    reported = capture_errors do
      assert_raises(Conversation::Submission::Conflict) { ReceivedMail.new(mail, message_id: "conflict-1@example.com").deliver_to(@agent) }
    end
    assert_equal [ Conversation::Submission::Conflict ], reported.map { it[:error].class }
    assert_equal false, reported.sole[:handled]
    assert_equal({ agent_id: @agent.id }, reported.sole[:context].except(:rails))

    [ Conversation::Mismatch, Conversation::Submission::TooLarge ].each_with_index do |error_class, index|
      original_receive = Conversation.instance_method(:receive)
      Conversation.define_method(:receive) { |*, **, &| raise error_class }
      begin
        reported = capture_errors do
          assert_nothing_raised { ReceivedMail.new(mail, message_id: "err-#{index}@example.com").deliver_to(@agent) }
        end
        assert_equal [ error_class ], reported.map { it[:error].class }
        assert_equal true, reported.sole[:handled]
        assert_equal :error, reported.sole[:severity]
        assert_equal({ agent_id: @agent.id }, reported.sole[:context].except(:rails))
      ensure
        Conversation.define_method(:receive, original_receive)
      end
    end
  end

  test "deliver_to does not rescue unreachable Paused or ComputerHeld and answered does not rescue Caldav::Error" do
    mail = Mail.new(from: "a@example.com", to: "b@example.com", subject: "Hi", body: "Body")
    [ Conversation::Submission::Paused, Conversation::Submission::ComputerHeld ].each_with_index do |error_class, index|
      original_receive = Conversation.instance_method(:receive)
      Conversation.define_method(:receive) { |*, **, &| raise error_class }
      begin
        assert_raises(error_class) { ReceivedMail.new(mail, message_id: "unreach-#{index}@example.com").deliver_to(@agent) }
      ensure
        Conversation.define_method(:receive, original_receive)
      end
    end

    assert_not_includes ReceivedMail::CALENDAR_ANSWER_ERRORS, DurableAssistants::Caldav::Error
  end

  test "deliver_to still re-raises delivery errors when source is gmail" do
    mail = Mail.new(from: "a@example.com", to: "b@example.com", subject: "Hi", body: "Body", message_id: "<gmail-1@example.com>")
    stub_request(:post, "#{SIDECAR}/v1/conversations/c-1/submissions")
      .to_return(status: 502, body: { error: "operation_failed" }.to_json)

    reported = capture_errors do
      assert_raises(DurableAssistants::PiDurable::Client::Error) do
        ReceivedMail.new(mail, message_id: "gmail-1@example.com", source: :gmail).deliver_to(@agent)
      end
    end

    matches = reported.select { it[:error].is_a?(DurableAssistants::PiDurable::Client::Error) && it[:context].except(:rails) == { agent_id: @agent.id } }
    assert_empty matches
  end

  private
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

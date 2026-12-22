require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/text_journey_helper"
require_relative "../test_helpers/email_test_helper"

# Her run ended while Rails couldn't be reached: the sidecar's last sync and
# frame were lost. The minute's sweep takes the reply before it settles the
# run, so she is answered, once. An alarm or routine it settles is a replay
# and goes to no one, in any delivery mode.
class LostFinalFrameJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper, EmailTestHelper, ActionMailbox::TestHelper

  setup do
    start_journey
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @state = { status: "running" }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return { { body: @state.to_json } }
  end

  teardown do
    remove_email_settings
    end_journey
  end

  test "a text whose last sync and frame were lost is answered by the sweep, once" do
    owner_texts("What's on Thursday?")
    run_ended_unheard("Dentist at noon.")
    sweep
    travel(2.hours) { sweep }

    assert_equal "idle", @conversation.reload.execution_status
    assert_equal [ "Dentist at noon." ], texts_to_owner
  end

  test "the last frame arriving after the sweep has answered sends nothing more" do
    owner_texts("What's on Thursday?")
    run_ended_unheard("Dentist at noon.")
    sweep
    frame(busy: false)

    assert_equal [ "Dentist at noon." ], texts_to_owner
  end

  # On 8 Dec her alarms' answers went to her owner's inbox. Signed as her own
  # alarm, or marked as automatic (RFC 3834), mail from her owner's own address
  # gets no way back as it arrives (ReceivedMail#answer_back), so the sweep has
  # nowhere to send it either.
  { "her own alarm" => -> { { AlarmMailer::HEADER => @agent.generate_token_for(:own_alarm) } },
    "a reminder marked automatic" => -> { { "Auto-Submitted" => "auto-generated" } } }.each do |what, headers|
    test "#{what}, mailed from her owner's address, whose last sync and frame were lost answers no one" do
      receive_inbound_email_from_mail(from: "Owner <#{@owner.email}>", to: @agent.email_address, subject: "Reminder: dentist",
        body: "Dentist at noon.", message_id: "reminder-1@example.test", **instance_exec(&headers))
      settle_jobs
      assert_nil @conversation.submissions.sole.answer_back, "no way back, from the start"
      run_ended_unheard("You have the dentist at noon.")
      sweep
      frame(busy: false)
      travel(2.hours) { sweep }

      assert_includes @conversation.messages.where(role: "assistant").pluck(:content), "You have the dentist at noon."
      assert_empty ActionMailer::Base.deliveries
      assert_empty @texts
    end
  end

  { "Task alarm" => "your own calendar and task lists", "Routine" => "your schedule" }.each do |via, from|
    test "headless, a #{via} turn the sweep settles sends nothing" do
      @agent.update!(delivery: "headless")
      turn(via, from, 1)
      run_ended_unheard("Your 9:00 is moved.")
      sweep
      travel(2.hours) { sweep }

      assert_equal "idle", @conversation.reload.execution_status
      assert_empty @texts
      assert_empty ActionMailer::Base.deliveries
    end
  end

  test "headless, an alarm ending live is delivered to her owner, and an empty one is not" do
    @agent.update!(delivery: "headless")
    turn("Task alarm", "your own calendar and task lists", 1)
    run_ended_unheard("Your 9:00 is moved.")
    frame(busy: false)
    assert_equal [ "Reminder: Your 9:00 is moved." ], texts_to_owner

    turn("Task alarm", "your own calendar and task lists", 2)
    run_ended_unheard(nil, entry: 3)
    frame(busy: false)
    assert_equal [ "Reminder: Your 9:00 is moved." ], texts_to_owner
  end

  # The sweep ends it as stalled, then a later pull brings its words
  # (Conversation#recover_by moves it from error to idle).
  test "headless, a routine the sweep ends as stalled is never answered, even when its words arrive later" do
    @agent.update!(delivery: "headless")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/cancellations").to_return(body: { cancelled: true }.to_json)
    turn("Routine", "your schedule", 1)
    run_ended_unheard(nil)
    @conversation.sync!
    @state = { status: "running" }
    sweep
    travel(Conversation::QUIET_LIMIT + 1.minute) { sweep }
    assert_equal "error", @conversation.reload.execution_status

    run_ended_unheard("Summary sent.", entry: 1, started: false)
    @conversation.sync!
    settle_jobs
    assert_equal "idle", @conversation.reload.execution_status
    assert_empty @texts
    assert_empty ActionMailer::Base.deliveries
  end

  private
    def turn(via, from, n)
      @conversation.receive("Due now", from: from, via: via, trusted: true, request_id: "#{via.parameterize}:#{n}",
        quiet_ok: true, owners_reminder: via == "Task alarm")
      settle_jobs
    end

    def frame(busy:)
      conversation = @conversation.reload
      post "http://127.0.0.1/agent/frames", headers: rails_bearer, as: :json, params: { actorId: conversation.user_id.to_s,
        workspaceId: conversation.agent_id.to_s, conversationId: conversation.durable_id, seq: (@seq = @seq.to_i + 1), busy: busy, tail: "", failure: nil }
      assert_response :no_content
      settle_jobs
    end

    # The run started; the sidecar now holds its entries and says it is idle. Rails heard neither.
    def run_ended_unheard(reply, entry: 1, started: true)
      frame(busy: true) if started
      asked = @conversation.submissions.order(:id).last.request_id
      entries = [ { id: "u-#{entry}", entryId: entry, role: "user", content: "[Message]", requestId: asked } ]
      entries << { id: "a-#{entry}", entryId: entry + 1, role: "assistant", content: reply } if reply
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: entries, cursor: nil, more: false }.to_json)
      @state = { status: "idle" }
    end

    def sweep
      ConversationRecoveryJob.perform_now
      settle_jobs
    end
end

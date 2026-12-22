require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/email_test_helper"

# Everyone who writes to an agent writes into its one thread. Someone outside the workspace is sent its final words only
# where everything still open there is theirs (Conversation::TheirsAlone).
class AnswerOnlyWhoAskedTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  OWNER_CELL, MEMBER_CELL, OUTSIDE_CELL = "6045550199", "6045550177", "6045550111"
  OUTSIDE_MAIL, OTHER_CELL, OTHER_MAIL = "dana@customer.example", "6045550122", "lee@other.example"
  WORK = %w[ Helper Approval Workflow ].freeze
  PRIVATE = "Your chequing account is at $412.".freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @texts = stub_voipms
    @owner = create_user(name: "Olive", email: "owner@example.com")
    @member = create_user(name: "Mara", email: "mara@example.com")
    @agent = @owner.agents.sole
    @agent.update_columns(phone_number: "4165550123")
    @workspace = @agent.workspace
    @workspace.memberships.create!(user: @member, role: "member", phone_number: MEMBER_CELL)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: OWNER_CELL, confirmed_at: Time.current, texts_agreed_at: Time.current)
    [ OUTSIDE_CELL, OUTSIDE_MAIL, OTHER_CELL, OTHER_MAIL ].each { @workspace.contact_routes.create!(contact: it, agent: @agent) }
    @conversation = create_conversation(@agent)
    @sent = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do |request|
      next { status: 503, body: { error: "unavailable" }.to_json } if @refusing
      @sent << JSON.parse(request.body)
      { status: 202, body: { id: 31, status: @queued ? "queued" : "placed" }.to_json }
    end
    @entries = []
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/entries}).to_return { { body: { entries: @entries, cursor: nil, more: false }.to_json } }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(body: { status: "idle" }.to_json)
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "someone outside who wrote alone is answered, by text and by email" do
    text_from OUTSIDE_CELL
    answers "We open at nine."
    email_from OUTSIDE_MAIL
    answers "The quote goes Friday."

    assert_equal [ "We open at nine." ], heard_by(OUTSIDE_CELL)
    assert_equal [ "The quote goes Friday." ], mail_to(OUTSIDE_MAIL)
  end

  # Each by text and by email.
  { "text" => :text_from_outside, "email" => :email_from_outside }.each do |channel, written|
    test "a #{channel} from outside still waiting on a card: what she then tells the owner, by text or by email, is the owner's alone" do
      { "text" => -> { text_from OWNER_CELL, name: "Olive", id: "o" }, "email" => -> { email_from "owner@example.com", id: "o", owners_own: true } }.each do |by, owner_writes|
        send(written, id: by)
        ends_on_a_call
        owner_writes.call
        answers PRIVATE
      end

      assert_nothing_outside
      assert_includes heard_by(OWNER_CELL), PRIVATE
      assert mail_to("owner@example.com").any? { it.start_with?(PRIVATE) }
    end

    test "a #{channel} from outside still waiting on a card: nor what she tells the owner in the app, or says to a routine or an alarm of the owner's" do
      [ -> { typed "How much is in chequing?" },
        -> { came_in "routine:1", "Routine", "your schedule", nil },
        -> { came_in "alarm:1", "Task alarm", "your own calendar and task lists", nil } ].each_with_index do |turn, i|
        send(written, id: "t#{i}")
        ends_on_a_call
        turn.call
        answers PRIVATE
        assert_nothing_outside
      end
    end

    test "a #{channel} from outside in one turn with the owner's, whichever came first: the answer goes to the owner alone" do
      send(written)
      text_from OWNER_CELL, name: "Olive", id: "2"
      answers PRIVATE
      text_from OWNER_CELL, name: "Olive", id: "3"
      send(written, id: "4")
      answers "#{PRIVATE} Still."

      assert_nothing_outside
      assert_includes heard_by(OWNER_CELL), "#{PRIVATE} Still."
    end

    test "a #{channel} from outside is answered once others' messages have a finished answer, and their own try again after a failure is too" do
      text_from OWNER_CELL, name: "Olive", id: "o1"
      send(written, id: "a")
      answers PRIVATE
      send(written, id: "b")
      answers "First."

      send(written, id: "c")
      fails_in_the_thread
      send(written, id: "d")
      answers "Second."

      assert_equal [ "First.", Conversation::AnswerBack.unfinished_line, "Second." ], heard_outside
    end

    # Each leaves the owner's question open: her next answer may be to that.
    { "failed" => :fails_in_the_thread, "was stopped partway" => :stopped_partway, "had no words" => :says_nothing, "ended on a call" => :ends_on_a_call }.each do |how, reply|
      test "a #{channel} from outside after the owner's question, whose reply #{how}: not answered until the owner is" do
        typed "How much is in chequing?"
        send(reply)
        send(written, id: "a")
        answers PRIVATE
        assert_nothing_outside

        send(written, id: "b")
        answers "We open at nine."
        assert_equal [ "We open at nine." ], heard_outside
      end
    end

    test "a #{channel} from outside after the owner's question failed and she asked again: answered once she has been" do
      text_from OWNER_CELL, name: "Olive", id: "o1"
      fails_in_the_thread
      text_from OWNER_CELL, name: "Olive", id: "o2"
      answers PRIVATE
      send(written, id: "a")
      answers "We open at nine."

      assert_equal [ "We open at nine." ], heard_outside
      assert_includes heard_by(OWNER_CELL), PRIVATE
    end

    test "a #{channel} from outside while the owner's work is still open: not answered until it has been reported and answered" do
      WORK.each_with_index do |via, i|
        ActionMailer::Base.deliveries.clear
        @texts.clear
        typed "Look it up"
        owners = starts via, open: true
        answers "On it."
        send(written, id: "x#{i}")
        answers PRIVATE
        assert_nothing_outside

        finishes owners
        send(written, id: "y#{i}")
        answers PRIVATE
        assert_nothing_outside

        reports owners, via
        answers PRIVATE
        assert_nothing_outside
        send(written, id: "z#{i}")
        answers "We open at nine."
        assert_equal [ "We open at nine." ], heard_outside, via
      end
    end

    test "what a #{channel} from outside was not sent never goes later: not when the end is told again, nor by the sweep" do
      send(written)
      text_from OWNER_CELL, name: "Olive", id: "2"
      answers PRIVATE
      perform_enqueued_jobs { 2.times { @conversation.reload.answer_back } }
      travel 2.hours
      perform_enqueued_jobs { ConversationRecoveryJob.perform_now }
      typed "And savings?"
      answers "Savings are at $90."

      assert_nothing_outside
    end
  end

  test "two outside waiting at once, by text and by email, on one channel or two: neither is sent an answer that may be about the other" do
    [ [ OUTSIDE_CELL, OTHER_CELL ], [ OUTSIDE_MAIL, OTHER_MAIL ], [ OUTSIDE_CELL, OTHER_MAIL ] ].each_with_index do |pair, i|
      [ -> { }, -> { ends_on_a_call } ].each_with_index do |between, j|
        pair.each_with_index do |from, k|
          between.call if k == 1
          from.include?("@") ? email_from(from, id: "#{i}#{j}#{k}") : text_from(from, id: "#{i}#{j}#{k}")
        end
        answers "Dana's appointment is at ten."
      end
    end

    assert_nothing_outside
  end

  # Core has no group texts: each arrives as its sender's own, to be answered to that number alone. An email to a group
  # is one message, answered to its sender alone.
  test "the owner and someone outside in one group text or one email thread: the owner's answer reaches the owner alone" do
    text_from OWNER_CELL, name: "Olive", id: "g1"
    text_from OUTSIDE_CELL, id: "g2"
    text_from OWNER_CELL, name: "Olive", id: "g3"
    answers PRIVATE
    assert_nothing_outside

    ActionMailer::Base.deliveries.clear
    @agent.update!(email_name: "ada")
    group_mail from: "owner@example.com", cc: OUTSIDE_MAIL, id: "m1@example.com"
    group_mail from: OUTSIDE_MAIL, cc: "owner@example.com", id: "m2@example.com"
    answers PRIVATE

    assert_nothing_outside
    assert_equal [ [ "owner@example.com" ] ], ActionMailer::Base.deliveries.map(&:destinations)
  end

  test "two of her own people in one turn are each answered, as before" do
    text_from OWNER_CELL, name: "Olive"
    text_from MEMBER_CELL, name: "Mara", id: "2"
    answers "Lunch is at noon."

    assert_equal [ [ "Lunch is at noon." ] ] * 2, [ heard_by(OWNER_CELL).first(1), heard_by(MEMBER_CELL).first(1) ]
  end

  test "a failed turn still tells each of them it couldn't finish: that names no one" do
    text_from OUTSIDE_CELL
    text_from OWNER_CELL, name: "Olive", id: "2"
    ends failure: "model_error"

    assert_equal [ [ Conversation::AnswerBack.unfinished_line ] ] * 2, [ heard_by(OUTSIDE_CELL), heard_by(OWNER_CELL) ]
  end

  # The approval card is still open when the owner writes: her own approval, not a stand-in call.
  { "text" => :text_from_outside, "email" => :email_from_outside }.each do |channel, written|
    test "an outside person waiting on an approval card by #{channel} while the owner writes: the owner's answer is hers alone, then and once she approves" do
      send(written)
      card = starts "Approval", open: true
      ends
      text_from OWNER_CELL, name: "Olive", id: "o"
      answers PRIVATE
      assert_nothing_outside
      assert_includes heard_by(OWNER_CELL), PRIVATE

      finishes card
      reports card, "Approval"
      answers "Approved: the money moves today."
      assert_nothing_outside
    end
  end

  test "an approval, a helper or a workflow their own message led to doesn't keep her answer from them" do
    WORK.each_with_index do |via, i|
      text_from OUTSIDE_CELL, id: "w#{i}"
      own = starts via
      ends
      reports own, via
      answers "Done: #{via}."
    end

    assert_equal WORK.map { "Done: #{it}." }, heard_by(OUTSIDE_CELL)
  end

  test "nor does their own still open: she tells them where it stands" do
    text_from OUTSIDE_CELL
    starts "Approval", open: true
    answers "Asked. More soon."

    assert_equal [ "Asked. More soon." ], heard_by(OUTSIDE_CELL)
  end

  test "one a script of theirs raised doesn't either" do
    text_from OUTSIDE_CELL
    card = starts "Approval", nested: true
    ends
    reports card, "Approval"
    answers "Booked for ten."

    assert_equal [ "Booked for ten." ], heard_by(OUTSIDE_CELL)
  end

  test "work begun before they wrote is someone else's, and its answer isn't sent to them" do
    WORK.each_with_index do |via, i|
      text_from OWNER_CELL, name: "Olive", id: "o#{i}"
      owners = starts via
      answers "On it."
      text_from OUTSIDE_CELL, id: "e#{i}"
      reports owners, via
      answers PRIVATE
      assert_nothing_outside
    end
  end

  # Their message waits while she is busy, so the owner's work can begin after they wrote and before
  # she reads it.
  WORK.each do |via|
    { "text" => OUTSIDE_CELL, "email" => OUTSIDE_MAIL }.each do |channel, from|
      test "the owner's #{via.downcase} begun after a #{channel} from outside was written, and before she read it, isn't sent to them" do
        text_from OWNER_CELL, name: "Olive", id: "o"
        taken_in = channel == "text" ? written_by_text(from, id: "w") : written_by_email(from, id: "w")
        travel 1.minute
        owners = starts via, nested: via == "Approval"
        answers "On it."
        came_in_as taken_in, "Plan my week"
        reports owners, via
        answers PRIVATE

        assert_nothing_outside
      end
    end
  end

  test "a message with no record of who sent it may be anyone's, so its answer isn't sent to them" do
    [ "unknown-1", nil ].each_with_index do |request_id, i|
      text_from OUTSIDE_CELL, id: "u#{i}"
      came_in_as request_id, "How much is in chequing?"
      answers PRIVATE
      assert_nothing_outside
    end
  end

  test "work whose call isn't in the thread is no one's we know, so its answer isn't sent to them" do
    text_from OUTSIDE_CELL
    ends_on_a_call
    reports @conversation.helpers.create!(call_id: "toolu_unknown", task: "Look it up", state: "done"), "Helper"
    answers PRIVATE

    assert_nothing_outside
  end

  # A reply saved before replies were marked, or by a sidecar from before: whether it finished isn't known.
  test "a reply with no mark that it finished leaves the owner's question open, until one that has it" do
    typed "How much is in chequing?"
    stopped_partway
    text_from OUTSIDE_CELL, id: "a"
    answers PRIVATE
    assert_nothing_outside

    text_from OUTSIDE_CELL, id: "b"
    answers "We open at nine."
    assert_equal [ "We open at nine." ], heard_outside
  end

  # A routine nobody asked anything of, that had nothing to say (quiet_ok) and ended properly.
  { "text" => :text_from_outside, "email" => :email_from_outside }.each do |channel, written|
    test "a #{channel} from outside after the owner's routine or alarm ended properly with nothing to say is answered" do
      { "routine" => "Routine", "alarm" => "Task alarm" }.each_with_index do |(kind, via), i|
        2.times { |n| runs_quietly "#{kind}:#{i}#{n}", via }
        send(written, id: "q#{i}")
        answers "We open at nine #{i}."
      end

      assert_equal [ "We open at nine 0.", "We open at nine 1." ], heard_outside
    end
  end

  test "a quiet routine leaves something open where it was stopped, failed, was asked something, or left work of its own" do
    { "stopped" => -> { quietly("routine:1"); ends_blank(finished: false) },
      "failed" => -> { quietly("routine:2"); fails_in_the_thread },
      "still at work" => -> { quietly("routine:3") },
      "asked by the owner meanwhile" => -> { quietly("routine:4"); typed "How much is in chequing?"; ends_blank },
      "after the owner's open question" => -> { typed "How much is in chequing?"; fails_in_the_thread; runs_quietly "routine:5" },
      "its helper at work" => -> { quietly("routine:6"); starts "Helper", open: true; ends_blank }
    }.each_with_index do |(how, before), i|
      before.call
      text_from OUTSIDE_CELL, id: "r#{i}"
      answers PRIVATE
      assert_empty heard_outside, how
    end
  end

  test "a run that isn't a quiet one and had no words still leaves its message open" do
    came_in "page:1", "Page", "a visitor to your page", nil
    ends_blank
    text_from OUTSIDE_CELL
    answers PRIVATE
    assert_nothing_outside
  end

  test "she is told once that an answer was held back from someone outside, and not what it said" do
    { "text" => [ OUTSIDE_CELL, "send_text" ], "email" => [ OUTSIDE_MAIL, "send_email" ] }.each_with_index do |(channel, (to, tool)), i|
      typed "How much is in chequing?"
      channel == "text" ? text_from(to, id: "h#{i}") : email_from(to, id: "h#{i}")
      answers PRIVATE
      perform_enqueued_jobs { @conversation.reload.answer_back }

      told = held_back_reports
      assert_equal i + 1, told.size
      assert_match(/Your last answer was not sent to #{Regexp.escape(Workspace::Contact.label(to))}/, told.last["content"])
      assert_match tool, told.last["content"]
      assert_no_match "412", told.last["content"]
      assert_nothing_outside
      came_in_as told.last["requestId"], told.last["content"]
      answers "I haven't answered them yet."
    end
  end

  test "the report of an answer held back reads as approved, by text and by email" do
    { text_from: [ OUTSIDE_CELL, "(604) 555-0111", "send_text to 6045550111" ], email_from: [ OUTSIDE_MAIL, OUTSIDE_MAIL, "send_email to dana@customer.example" ] }
      .each do |writes, (from, shown, with)|
        typed "How much is in chequing?"
        send(writes, from)
        answers PRIVATE

        told = @sent.last["content"]
        assert_match "Your last answer was not sent to #{shown}. Something from another person was still open when you wrote it, so parts of it " \
          "may not be meant for them. They have had no reply to their last message.", told
        assert_match "Don't send them that answer. If they need a reply, write a new one with only what is meant for them, and send it with #{with}.", told
      end
  end

  { "text" => :text_from_outside, "email" => :email_from_outside }.each do |channel, written|
    test "what she writes to the report of a #{channel} held back goes to no one outside, alone or with their next message" do
      typed "How much is in chequing?"
      send(written, id: "a")
      answers PRIVATE
      came_in_as held_back_reports.sole["requestId"], held_back_reports.sole["content"]
      answers "Noted: chequing is at $412."
      assert_nothing_outside

      typed "And savings?"
      send(written, id: "b")
      answers PRIVATE
      send(written, id: "c")
      came_in_as held_back_reports.last["requestId"], held_back_reports.last["content"]
      answers "Noted: savings too."
      assert_nothing_outside
    end

    test "one #{channel} held back makes one report, however often its end is told, and what she writes to it makes none" do
      typed "How much is in chequing?"
      send(written)
      answers PRIVATE
      came_in_as held_back_reports.sole["requestId"], held_back_reports.sole["content"]
      3.times { |n| answers "Noted #{n}." }
      perform_enqueued_jobs { 3.times { @conversation.reload.answer_back } }
      travel 2.hours
      perform_enqueued_jobs { ConversationRecoveryJob.perform_now }

      assert_equal 1, held_back_reports.size
      assert_nothing_outside
    end
  end

  test "she isn't told so where they were answered, where she wrote to them herself, or of a member" do
    text_from OUTSIDE_CELL
    answers "We open at nine."
    text_from OWNER_CELL, name: "Olive", id: "o"
    answers PRIVATE
    typed "Tell them we're shut on Monday."
    text_from OUTSIDE_CELL, id: "2"
    @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: "",
      toolCalls: [ { id: "toolu_sent", name: "send_text", arguments: { to: OUTSIDE_CELL, body: "Shut on Monday." } } ] }
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_sent", tool_name: "send_text", arguments: { "to" => OUTSIDE_CELL, "body" => "Shut on Monday." }, digest: "d", state: "succeeded")
    answers "Told them."

    assert_empty held_back_reports
  end

  # Handed in, and waiting for her to read it, it is still open.
  WORK.each do |via|
    test "the owner's #{via.downcase} whose report she hasn't read yet is open: someone outside is answered once she has" do
      typed "Look it up"
      owners = starts via
      answers "On it."
      @queued = true
      waiting = written reported_as(owners, via), via, "work you started", nil
      owners.update_columns(delivered_at: Time.current) if owners.respond_to?(:delivered_at)
      @queued = false
      text_from OUTSIDE_CELL, id: "a"
      answers PRIVATE
      assert_nothing_outside

      came_in_as waiting, "Plan my week"
      answers PRIVATE
      text_from OUTSIDE_CELL, id: "b"
      answers "We open at nine."
      assert_equal [ "We open at nine." ], heard_outside
    end
  end

  # Past the hour its first send is given up (Submission#give_up), then the sweep hands it in.
  [ 5, 65 ].each do |minutes|
    test "the owner's helper handed in #{minutes} minutes after it ended is open until she has read it" do
      typed "Look it up"
      owners = starts "Helper", open: true
      answers "On it."
      @refusing = true
      assert_raises(DurableAssistants::PiDurable::Client::Error) { owners.receive(state: "done", answer: "At $412.") }
      travel minutes.minutes
      @refusing, @queued = false, true
      perform_enqueued_jobs { ConversationRecoveryJob.perform_now }
      assert owners.reload.delivered_at, "handed in"
      @queued = false
      text_from OUTSIDE_CELL, id: "a"
      answers PRIVATE
      assert_nothing_outside

      came_in_as "helper:#{owners.call_id}", "Plan my week"
      answers PRIVATE
      text_from OUTSIDE_CELL, id: "b"
      answers "We open at nine."
      assert_equal [ "We open at nine." ], heard_outside
    end
  end

  # The note of what the owner cancelled (Submission#prepare_payload) names it, and what it had done.
  { "Helper" => "helpers_cancelled", "Workflow" => "workflows_cancelled" }.each do |via, note|
    test "the owner's cancelled #{via.downcase} is told with the next message from her side, never with one from outside or a report of their work" do
      typed "Look it up"
      owners = starts via, open: true
      answers "On it."
      owners.update_columns(state: "cancelled", finished_at: Time.current)

      text_from OUTSIDE_CELL
      email_from OUTSIDE_MAIL
      own = starts "Helper"
      reports own, "Helper"
      came_in "page:1", "Page", "a visitor to your page", nil
      answers "We open at nine."
      assert_empty sent_with(note)
      assert_nil owners.reload.told_at

      text_from MEMBER_CELL, name: "Mara", id: "m"
      assert_equal [ "text:#{@agent.id}:m" ], sent_with(note)
      assert owners.reload.told_at, "told once"
      typed_in_app "And now?"
      assert_equal 1, sent_with(note).size
    end

    test "the owner's cancelled #{via.downcase} is told with her words typed in the app" do
      typed "Look it up"
      starts(via, open: true).update_columns(state: "cancelled", finished_at: Time.current)
      answers "On it."
      typed_in_app "And now?"

      assert_equal 1, sent_with(note).size
    end

    test "a message from outside saved with the note of a cancelled #{via.downcase}, from before it went only with her side's, isn't answered" do
      written = written_by_text(OUTSIDE_CELL, id: "old")
      cancelled = starts(via, open: true).tap { it.update_columns(state: "cancelled", finished_at: Time.current) }
      old = @conversation.submissions.find_by!(request_id: written)
      Conversation::Submission.where(id: old.id).update_all(context: old.context.merge((via == "Helper" ? "helpers" : "runs") => [ cancelled.id ])) # tenancy-ok: the row this test saved
      came_in_as written, "Plan my week"
      answers PRIVATE

      assert_nothing_outside
    end

    # Its answer goes to the address it asks replies to, which may be anyone's.
    test "the owner's cancelled #{via.downcase} isn't told with mail from a member's address that asks for replies outside" do
      starts(via, open: true).update_columns(state: "cancelled", finished_at: Time.current)
      @agent.update!(email_name: "ada")
      receive_inbound_email_from_mail(from: "mara@example.com", reply_to: OUTSIDE_MAIL, to: "ada@agents.example", subject: "Plan", body: "Any news?", message_id: "r1@example.com")

      assert_equal 1, @sent.size
      assert_empty sent_with(note)
    end
  end

  # Two more: the owner's helper or approval, and her question that failed.
  test "a helper or an approval the owner's running turn began while theirs waited is the owner's, and its answer isn't sent to them" do
    [ [ :helper, "Helper" ], [ :invocation, "Approval" ] ].each_with_index do |(work, via), i|
      travel 1.minute
      typed "How much is in chequing?"
      back = Conversation::AnswerBack.to(@agent, "Text", OUTSIDE_CELL)
      @conversation.reload.receive("Are you open?", from: OUTSIDE_CELL, via: "Text", request_id: "text:#{@agent.id}:w#{i}", answer_back: back)
      travel 1.minute
      begun = send(work)
      answers "Looking into it."
      came_in_as "text:#{@agent.id}:w#{i}", "Are you open?"
      reports begun, via
      answers PRIVATE
      assert_empty heard_by(OUTSIDE_CELL), via
    end
  end

  test "an owner's question whose run failed is still waiting: the next answer isn't sent outside" do
    typed "How much is in chequing?"
    fails_in_the_thread
    text_from OUTSIDE_CELL
    answers PRIVATE
    assert_nothing_outside
  end

  private
    def text_from(number, id: "1", name: nil) = came_in_as(written_by_text(number, id:, name:), "Plan my week")
    def email_from(address, id: "1", owners_own: false) = came_in_as(written_by_email(address, id:, owners_own:), "Plan my week")

    # Saved, and waiting its turn: not yet in the thread.
    def written_by_text(number, id:, name: nil)
      written "text:#{@agent.id}:#{id}", "Text", name || number, Conversation::AnswerBack.to(@agent, "Text", number)
    end

    def written_by_email(address, id:, owners_own: false)
      written "email:#{@agent.id}:#{id}", "Email", address, Conversation::AnswerBack.to(@agent, "Email", address, subject: "Plan", message_id: "<#{id}@example.com>"), owners_own: owners_own
    end

    def written(request_id, via, from, back, **more)
      @conversation.reload.receive("Plan my week", from: from, via: via, request_id: request_id, answer_back: back, **more)
      request_id
    end

    # Taken in by the sidecar, so its words are the newest in her thread.
    def came_in(request_id, via, from, back) = came_in_as(written(request_id, via, from, back), "Plan my week")

    def came_in_as(request_id, words)
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "user", content: words, requestId: request_id }
    end

    def text_from_outside(id: "1") = text_from(OUTSIDE_CELL, id:)
    def email_from_outside(id: "1") = email_from(OUTSIDE_MAIL, id:)
    def heard_outside = [ OUTSIDE_CELL, OTHER_CELL ].flat_map { heard_by(it) } + [ OUTSIDE_MAIL, OTHER_MAIL ].flat_map { mail_to(it) }
    def assert_nothing_outside = assert_empty(heard_outside)

    def group_mail(from:, cc:, id:)
      receive_inbound_email_from_mail(from:, to: "ada@agents.example", cc:, subject: "Plan", body: "How much is in chequing?", message_id: id)
      came_in_as @conversation.submissions.order(:id).last.request_id, "How much is in chequing?"
    end

    def typed(words)
      came_in_as (id = "typed-#{SecureRandom.hex(4)}"), words
      taken = %i[ accepted_at acknowledged_at compacted_at ].index_with { Time.current }
      @conversation.submissions.create!(request_id: id, input_digest: "d", payload_digest: "d", definition_digest: "d", **taken)
    end

    def typed_in_app(words) = @conversation.reload.submit(words, request_id: "app-#{SecureRandom.hex(4)}")

    def held_back_reports = @sent.select { it["requestId"].start_with?("answer_held_back:") }

    # The messages the note went with.
    def sent_with(note) = @sent.select { it["content"].to_s.include?("<#{note}>") }.map { it["requestId"] }

    def helper = starts("Helper")
    def invocation = starts("Approval")

    # Her reply makes the call that begins it, as the thread records each. `open`: still at work, or waiting on its person.
    def starts(via, nested: false, open: false)
      id = "toolu_#{SecureRandom.hex(4)}"
      calls_a_tool id
      case via
      when "Helper" then @conversation.helpers.create!(call_id: id, task: "Look it up", state: open ? "running" : "done")
      when "Workflow"
        @conversation.workflows.create!(name: "Look it up", kind: "fan_out", steps: [ { "task" => "Look it up" } ]).runs.create!(call_id: id, state: open ? "running" : "done")
      when "Approval"
        @conversation.invocations.create!(task_id: "7", call_id: nested ? "#{id}/7:1" : id, tool_name: "forget_note", arguments: {}, digest: "d",
          handed_back_at: Time.current, state: open ? "awaiting_person" : "succeeded", expires_at: 1.day.from_now)
      end
    end

    def finishes(work) = work.update_columns(state: work.is_a?(Invocation) ? "succeeded" : "done", updated_at: Time.current)

    # What it sends into the thread when it is done.
    def reports(work, via)
      came_in reported_as(work, via), via, "work you started", nil
      work.update_columns(delivered_at: Time.current) if work.respond_to?(:delivered_at)
    end

    def reported_as(work, via)
      { "Helper" => "helper:#{work.call_id}", "Workflow" => "workflow:#{work.id}", "Approval" => "invocation:#{work.id}" }.fetch(via)
    end

    def calls_a_tool(id)
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: "",
        toolCalls: [ { id: id, name: "remember_note", arguments: {} } ] }
    end

    # Her words of no words, and her failed reply, as the sidecar records each: her run is done with what it read.
    def says_nothing = answers("")

    def fails_in_the_thread
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: "", isError: true }
      ends failure: "model_error"
    end

    def runs_quietly(request_id, via = "Routine")
      quietly request_id, via
      ends_blank
    end

    def quietly(request_id, via = "Routine")
      @conversation.reload.receive("Check the inbox", from: "your schedule", via: via, request_id: request_id, quiet_ok: true)
      came_in_as request_id, "Check the inbox"
    end

    # No words, and marked as ended properly unless it wasn't.
    def ends_blank(finished: true)
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: "", **(finished ? { finished: true } : {}) }
      ends
    end

    # Her person pressed Stop, or it was cut off: what she had said is kept.
    def stopped_partway
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: "Your chequing" }
      ends
    end

    # Her run stops on a call with nothing said, as where an approval's card is handed back.
    def ends_on_a_call
      calls_a_tool "c#{@entries.size}"
      ends
    end

    def answers(words)
      @entries << { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, role: "assistant", content: words, finished: true }
      ends
    end

    def ends(failure: nil)
      @conversation.reload.pull
      @seq = @seq.to_i + 2
      @conversation.reload.receive_frame(seq: @seq - 1, busy: true, tail: "", failure: nil)
      perform_enqueued_jobs { @conversation.reload.receive_frame(seq: @seq, busy: false, tail: "", failure: failure) }
    end

    def heard_by(number) = texts_in(@texts.select { it["dst"] == number })
    def mail_to(address) = ActionMailer::Base.deliveries.select { it.to == [ address ] }.map { it.text_part.decoded.strip }
end

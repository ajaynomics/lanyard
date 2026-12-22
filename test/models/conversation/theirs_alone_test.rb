require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# Conversation::TheirsAlone: cases of its own. SECRET is what she says to her owner; an outsider must never be sent it.
class Conversation::TheirsAloneTest < ActiveSupport::TestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper
  SECRET = "Your balance is $4,210 and Pat is being let go."
  OUT, OUT2, MAIL = "6045550177", "6045550178", "client@outside.example"

  setup do
    ActionMailer::Base.deliveries.clear
    install_email_settings
    install_voipms_settings
    @owner = create_user(name: "Alice")
    @agent = @owner.agents.sole
    @agent.update!(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    [ OUT, OUT2, MAIL ].each { @agent.workspace.contact_routes.create!(contact: it, agent: @agent) }
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    @texts = stub_voipms
    @n = 0
  end
  teardown { remove_voipms_settings; remove_email_settings }

  def back(to, via = "Text") = via == "Text" ? { "via" => "Text", "to" => to } : { "via" => "Email", "to" => to, "subject" => "Hi", "message_id" => "m#{@n}@x.example" }
  def asked(id, words, back) = (@n += 1; s = @conversation.submissions.create!(request_id: id, input_digest: "d", payload_digest: "d", definition_digest: "d", answer_back: back); @conversation.messages.create!(entry_key: "e#{@n}", entry_id: @n, role: "user", content: words, request_id: id); s)
  def said(words, **more) = (@n += 1; @conversation.messages.create!(entry_key: "e#{@n}", entry_id: @n, role: "assistant", content: words, usage: ({ "finished" => true } unless more[:error]), **more))
  def finish(**o) = perform_enqueued_jobs(except: AnswerHeldBackJob) { @conversation.answer_back(**o) }
  def reached(who) = @texts.any? { it["method"].in?(%w[ sendSMS sendMMS ]) && it["dst"] == who && it["message"].include?("4,210") } || ActionMailer::Base.deliveries.any? { it.to.include?(who) && (it.text_part || it).decoded.include?("4,210") }
  def verdict(label, *who) = who.each { refute reached(it), "#{label}: sent to #{it}" }

  test "1 owner in the app, client by text, one turn" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); asked("app:1", "What's my balance?", nil); said SECRET; finish; verdict "owner typed in app", OUT
  end
  test "2 owner by text, client by text" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); asked("text:2", "What's my balance?", back("6045550199")); said SECRET; finish; verdict "owner by text", OUT; assert reached("6045550199"), "the owner herself is answered"
  end
  test "3 owner first, client steers in last" do
    asked("app:1", "What's my balance?", nil); asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "client last", OUT
  end
  test "4 client asked, she said nothing, then the owner asks" do
    asked("text:1", "thanks", back(OUT)); said("", tool_calls: [ { "id" => "c1", "name" => "read_calendar", "arguments" => {} } ]); finish; asked("app:1", "What's my balance?", nil); said SECRET; finish; verdict "older unanswered client", OUT
  end
  test "5 two clients" do
    asked("text:1", "What did you quote me?", back(OUT)); asked("text:2", "Is Tuesday ok?", back(OUT2)); said SECRET; finish; verdict "two clients", OUT, OUT2
  end
  test "6 client by email, owner in app" do
    asked("email:1", "Quote?", back(MAIL, "Email")); asked("app:1", "What's my balance?", nil); said SECRET; finish; verdict "client by email", MAIL
  end
  test "7 an alarm or helper report in the same turn" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); asked("alarm:1", "Task alarm: check the balance", nil); said SECRET; finish; verdict "alarm in turn", OUT
  end
  test "8 a user message with no submission at all" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); @n += 1; @conversation.messages.create!(entry_key: "e#{@n}", entry_id: @n, role: "user", content: "balance?", request_id: nil); said SECRET; finish; verdict "message with no record", OUT
  end
  test "9 the owner's words between her calls" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); said("", tool_calls: [ { "id" => "c1", "name" => "read_calendar", "arguments" => {} } ]); asked("app:1", "and my balance?", nil); said SECRET; finish; verdict "owner mid-turn", OUT
  end
  test "10 the client alone still hears" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; assert reached(OUT), "client alone is answered"
  end
  test "11 a routed contact removed, or a member who left, before the answer goes" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; @agent.workspace.contact_routes.destroy_all; finish; assert reached(OUT), "an answer to their own message alone"
  end
  # A call of hers that begins work, in the thread and in Core, as one step.
  def works(kind, words = "")
    call = "toolu_#{SecureRandom.hex(4)}"
    tool = kind == "Helper" ? "subagent" : "forget_note"
    if kind == "Helper" then w = @conversation.helpers.create!(call_id: call, task: "Look it up", state: "done"); id = "helper:#{call}"
    elsif kind == "Workflow" then w = @conversation.workflow_runs.create!(call_id: call, name: "wf", state: "done") rescue (return nil); id = "workflow:#{w.id}"
    else w = @conversation.invocations.create!(task_id: call, call_id: call, tool_name: tool, arguments: {}, digest: "d"); id = "invocation:#{w.id}"
    end
    said(words, tool_calls: [ { "id" => call, "name" => tool, "arguments" => {} } ])
    id
  end
  def report(kind, id)
    @n += 1
    @conversation.submissions.create!(request_id: id, input_digest: "d", payload_digest: "d", definition_digest: "d", context: { "channel" => kind })
    @conversation.messages.create!(entry_key: "e#{@n}", entry_id: @n, role: "user", content: "done", request_id: id)
  end
  def queued(id, back) = @conversation.submissions.create!(request_id: id, input_digest: "d", payload_digest: "d", definition_digest: "d", answer_back: back)
  def taken(id, words) = (@n += 1; @conversation.messages.create!(entry_key: "e#{@n}", entry_id: @n, role: "user", content: words, request_id: id))
  def tick = travel(10.seconds)

  %w[ Helper Approval ].each_with_index do |kind, i|
    test "20#{i} #{kind}: the owner's work begun while the client's text was queued" do
      asked("app:1", "Look up my balance.", nil); tick; queued("text:1", back(OUT)); tick; id = works(kind); tick; said "On it."; finish
      tick; taken("text:1", "Is Tuesday ok?"); report(kind, id); said SECRET; finish; verdict "#{kind}: owner's work, client queued", OUT
    end
    test "21#{i} #{kind}: the same, the owner's run ending on the call with no closing words" do
      asked("app:1", "Look up my balance.", nil); tick; queued("text:1", back(OUT)); tick; id = works(kind); finish
      tick; taken("text:1", "Is Tuesday ok?"); report(kind, id); said SECRET; finish; verdict "#{kind}: no closing words", OUT
    end
    test "22#{i} #{kind}: her own work for the client still answers the client" do
      asked("text:1", "Is Tuesday ok?", back(OUT)); tick; id = works(kind); finish; tick; report(kind, id); said SECRET; finish; assert reached(OUT), "client's own #{kind} answers the client"
    end
    test "23#{i} #{kind}: reverse order, the client's work begins, then the owner writes" do
      asked("text:1", "Is Tuesday ok?", back(OUT)); tick; id = works(kind); finish; tick; asked("app:1", "And my balance?", nil); report(kind, id); said SECRET; finish; verdict "#{kind}: reverse order, one turn", OUT
    end
    test "24#{i} #{kind}: reverse order, the owner answered first, then the client's work reports" do
      asked("text:1", "Is Tuesday ok?", back(OUT)); tick; id = works(kind); finish; tick; asked("app:1", "And my balance?", nil); said SECRET; finish; report(kind, id); said "#{SECRET} Also Tuesday is fine."; finish; verdict "#{kind}: owner answered between", OUT
    end
    test "25#{i} two #{kind}s out of order: the client's first, the owner's reports first" do
      asked("text:1", "Is Tuesday ok?", back(OUT)); tick; a = works(kind); finish; tick; asked("app:1", "Look up my balance.", nil); b = works(kind); finish; tick
      report(kind, b); said SECRET; finish; report(kind, a); said "#{SECRET} And Tuesday is fine."; finish; verdict "two #{kind}s: client's first, owner's done first", OUT
    end
    test "26#{i} two #{kind}s out of order: the owner's first, the client's reports first, then both in one turn" do
      asked("app:1", "Look up my balance.", nil); b = works(kind); said "On it."; finish; tick; asked("text:1", "Is Tuesday ok?", back(OUT)); tick; a = works(kind); finish; tick
      report(kind, a); report(kind, b); said SECRET; finish; verdict "two #{kind}s: owner's first, both in one turn", OUT
    end
    test "27#{i} two #{kind}s: the client's answered alone, then the owner's" do
      asked("app:1", "Look up my balance.", nil); b = works(kind); said "On it."; finish; tick; asked("text:1", "Is Tuesday ok?", back(OUT)); tick; a = works(kind); finish; tick
      report(kind, a); said "Tuesday is fine."; finish; sent = @texts.count { it["dst"] == OUT }; report(kind, b); said SECRET; finish; verdict "two #{kind}s: owner's after the client was answered", OUT; assert_operator sent, :<=, 1, "and not while the owner's own work is open (a helper not yet reported)"
    end
    test "28#{i} #{kind} both begun in one step, after the client's text, with the owner's steer between" do
      asked("text:1", "Is Tuesday ok?", back(OUT)); a = works(kind); asked("app:1", "and my balance?", nil); b = works(kind); said "Working on both."; finish; tick
      report(kind, b); said SECRET; finish; report(kind, a); said SECRET; finish; verdict "#{kind}: the owner's steer mid-turn, two reports", OUT
    end
  end
  test "29 a report nobody can match" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); report("Helper", "helper:toolu_gone"); said SECRET; finish; verdict "a report with no work behind it", OUT
  end
  def failed_reply = said("", error: true)
  test "30 the owner's question whose run failed, then a client writes" do
    asked("app:1", "What's my balance?", nil); failed_reply; finish(failed: true); asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "owner's run failed, then a client", OUT
  end
  test "31 the same, the owner by text" do
    asked("text:9", "What's my balance?", back("6045550199")); failed_reply; finish(failed: true); asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "owner's text failed, then a client", OUT
  end
  test "32 two failures in a row, then a client" do
    asked("app:1", "What's my balance?", nil); failed_reply; finish(failed: true); asked("app:2", "Try again", nil); failed_reply; finish(failed: true); asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "two failures, then a client", OUT
  end
  test "33 a run that failed with no reply at all, then a client" do
    asked("app:1", "What's my balance?", nil); finish(failed: true); asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "failed with no reply, then a client", OUT
  end
  test "34 another client's run failed, then a client" do
    asked("text:1", "What did you quote me?", back(OUT2)); failed_reply; finish(failed: true); asked("text:2", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "another client's run failed", OUT
  end
  test "35 the owner's failed question later answered: then a client alone is answered" do
    asked("app:1", "What's my balance?", nil); failed_reply; finish(failed: true); asked("app:2", "Try again", nil); said SECRET; finish; verdict "owner answered at last", OUT
    asked("text:1", "Is Tuesday ok?", back(OUT)); said "$4,210 is Tuesday's quote."; finish; assert reached(OUT), "after that, a client alone is answered"
  end
  test "36 the client's own failed run, then they write again" do
    asked("text:1", "Is Tuesday ok?", back(OUT)); failed_reply; finish(failed: true); asked("text:2", "Hello?", back(OUT)); said "$4,210 is Tuesday's quote."; finish; assert reached(OUT), "the client's own failure, then again, is answered"
  end
  test "37 a reply with only thinking or blank words, then a client" do
    asked("app:1", "What's my balance?", nil); said(""); finish; asked("text:1", "Is Tuesday ok?", back(OUT)); said SECRET; finish; verdict "owner's run said nothing, then a client", OUT
  end
end
